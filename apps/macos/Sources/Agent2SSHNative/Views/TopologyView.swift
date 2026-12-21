import AppKit
import SwiftUI

// MARK: - Window coordinator

/// The single read-only topology window. Like the other tool windows it is a
/// singleton that does not touch the main window's layout or terminal focus.
@MainActor
final class TopologyCoordinator {
    private weak var workspace: Workspace?
    private var controller: TopologyWindowController?
    var onLocateHost: ((String) -> Void)?
    var onOpenTerminal: ((String) -> Void)?
    var onOpenExecution: ((String) -> Void)?
    var onOpenTunnels: (() -> Void)?

    init() {}

    func attach(_ workspace: Workspace) { self.workspace = workspace }

    func launch(selecting nodeID: String? = nil, kind: TopologyNode.Kind? = nil, query: String? = nil) {
        guard let workspace else { return }
        if let controller {
            controller.window?.makeKeyAndOrderFront(nil)
            if let target = nodeID { controller.select(nodeID: target) }
        } else {
            let created = TopologyWindowController(workspace: workspace, coordinator: self,
                                                   selecting: nodeID, kind: kind, query: query)
            controller = created
            created.showWindow(nil)
            created.window?.makeKeyAndOrderFront(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    func select(nodeID: String) { controller?.select(nodeID: nodeID) }

    func windowClosed(_ closed: TopologyWindowController) {
        guard controller === closed else { return }
        controller = nil
    }
}

@MainActor
final class TopologyWindowController: NSWindowController, NSWindowDelegate {
    let workspace: Workspace
    weak var coordinator: TopologyCoordinator?
    private var selectionRequest: String?

    init(workspace: Workspace, coordinator: TopologyCoordinator,
         selecting nodeID: String?, kind: TopologyNode.Kind?, query: String?) {
        self.workspace = workspace
        self.coordinator = coordinator
        self.selectionRequest = nodeID
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 720),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = L("连接拓扑 — Agent2SSH")
        window.minSize = NSSize(width: 820, height: 520)
        window.isReleasedWhenClosed = false
        window.center()
        let root = TopologyView(workspace: workspace, coordinator: coordinator,
                                initialSelection: nodeID, initialKind: kind, initialQuery: query ?? "")
        window.contentView = NSHostingView(rootView: root)
        super.init(window: window)
        window.delegate = self
        NotificationCenter.default.addObserver(self, selector: #selector(appearanceChanged),
                                               name: .appearancePreferencesChanged, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { NotificationCenter.default.removeObserver(self) }

    @objc private func appearanceChanged() {
        window?.title = L("连接拓扑 — Agent2SSH")
    }

    func select(nodeID: String) {
        selectionRequest = nodeID
        if let hosting = window?.contentView as? NSHostingView<TopologyView> {
            _ = hosting
        }
        NotificationCenter.default.post(name: .topologySelectRequest, object: nodeID)
    }

    func windowWillClose(_ notification: Notification) {
        coordinator?.windowClosed(self)
    }
}

extension Notification.Name {
    static let topologySelectRequest = Notification.Name("agent2ssh.topology.select")
}

// MARK: - View

private enum TopologyStateFilter: String, CaseIterable, Identifiable {
    case all, live, idle, problem, unknown
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: L("全部状态")
        case .live: L("已连接 / 监听中")
        case .idle: L("未连接 / 已停止")
        case .problem: L("异常")
        case .unknown: L("状态未知")
        }
    }
    func matches(_ runtime: TopologyRuntime) -> Bool {
        switch self {
        case .all: true
        case .live: runtime.isLive
        case .idle: runtime == .notConnected || runtime == .stopped
        case .problem: runtime.isProblem || runtime == .reconnecting
        case .unknown: runtime == .unknown
        }
    }
}

struct TopologyView: View {
    let workspace: Workspace
    var coordinator: TopologyCoordinator?
    @State private var initialSelection: String?
    @State private var initialKind: TopologyNode.Kind?
    @State private var initialQuery: String

    @State private var graph = TopologyGraph(nodes: [], edges: [], issues: [], online: false, statsAvailable: false)
    @State private var layout = TopologyLayout(positions: [:], columns: [:], size: (320, 200))
    @State private var loaded = false
    @State private var selectedID: String?
    @State private var query = ""
    @State private var kindFilter: TopologyNode.Kind?
    @State private var stateFilter: TopologyStateFilter = .all
    @State private var zoom: CGFloat = 1
    @State private var pan: CGSize = .zero
    @State private var dragOrigin: CGSize = .zero
    @State private var viewport: CGSize = .zero
    @State private var computing = false
    @State private var didInitialFit = false
    @State private var generation = UUID()
    @FocusState private var searchFocused: Bool

    init(workspace: Workspace, coordinator: TopologyCoordinator? = nil,
         initialSelection: String? = nil, initialKind: TopologyNode.Kind? = nil, initialQuery: String = "") {
        self.workspace = workspace
        self.coordinator = coordinator
        _initialSelection = State(initialValue: initialSelection)
        _initialKind = State(initialValue: initialKind)
        _initialQuery = State(initialValue: initialQuery)
        _query = State(initialValue: initialQuery)
        _kindFilter = State(initialValue: initialKind)
        _selectedID = State(initialValue: initialSelection)
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            if graph.nodes.isEmpty {
                emptyState
            } else {
                HStack(spacing: 0) {
                    canvas
                    Divider()
                    detailPane
                        .frame(width: 300)
                }
            }
            Divider()
            legendAndIssues
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .task(id: signature) { await recompute() }
        .onAppear {
            refreshWorkspace()
            // Tunnel counters and states are polled through the existing
            // read-only TunnelStore poll while the topology window is visible.
            workspace.tunnels.startPolling()
        }
        .onDisappear { workspace.tunnels.stopPolling() }
        .onReceive(NotificationCenter.default.publisher(for: .topologySelectRequest)) { note in
            if let id = note.object as? String, graph.node(id) != nil {
                selectedID = id
            }
        }
        .onChange(of: graph.nodes.map(\.id)) { _, ids in
            if let selectedID, !ids.contains(selectedID) { self.selectedID = nil }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("topology-view")
    }

    /// Everything the graph depends on. Counters are excluded on purpose so a
    /// busy tunnel does not rebuild the graph on every byte.
    private var signature: String {
        var parts: [String] = [workspace.available ? "1" : "0", workspace.hostRevision?.uuidString ?? "-"]
        for host in workspace.hosts {
            parts.append("h|\(host.name)|\(host.jumpHost ?? "")|\(host.proxyId ?? "")|\(host.host)|\(host.port ?? 22)|\(host.user ?? "")")
        }
        for proxy in workspace.proxies {
            parts.append("p|\(proxy.id)|\(proxy.name)|\(proxy.protocolName)|\(proxy.host)|\(proxy.port)")
        }
        for rule in workspace.tunnels.rules {
            parts.append("r|\(rule.id.uuidString)|\(rule.host)|\(rule.via ?? "")|\(rule.direction.rawValue)|\(rule.label)")
        }
        if workspace.tunnels.capability == .live {
            for rule in workspace.tunnels.rules {
                parts.append("s|\(rule.id.uuidString)|\(workspace.tunnels.stats[rule.id]?.state.rawValue ?? "-")")
            }
        } else {
            parts.append("s|-")
        }
        for entry in workspace.connections {
            parts.append("c|\(entry.host)|\(entry.connected)|\(entry.healthy)|\(entry.reconnecting)|\(entry.lastError != nil)")
        }
        return parts.joined(separator: "\n")
    }

    private func refreshWorkspace() {
        workspace.refreshOverview()
    }

    /// Builds the graph and its layout. Large graphs are computed off the main
    /// thread; a generation token drops a result that arrived after a newer
    /// snapshot. Selection and viewport survive every refresh.
    @MainActor
    private func recompute() async {
        let inputs = TopologyBuildInputs(
            hosts: workspace.hosts, proxies: workspace.proxies,
            rules: workspace.tunnels.rules, stats: workspace.tunnels.stats,
            statsAvailable: workspace.tunnels.capability == .live,
            connections: workspace.connections, online: workspace.available)
        let token = UUID()
        generation = token
        let first = !loaded
        if inputs.hosts.count > 200 || inputs.rules.count > 200 {
            computing = true
            let result = await Task.detached(priority: .userInitiated) {
                let graph = TopologyModel.build(hosts: inputs.hosts, proxies: inputs.proxies,
                                                rules: inputs.rules, stats: inputs.stats,
                                                statsAvailable: inputs.statsAvailable,
                                                connections: inputs.connections, online: inputs.online)
                return (graph, TopologyModel.layout(graph))
            }.value
            guard generation == token, !Task.isCancelled else { return }
            computing = false
            apply(result.0, result.1, first: first)
        } else {
            let graph = TopologyModel.build(hosts: inputs.hosts, proxies: inputs.proxies,
                                            rules: inputs.rules, stats: inputs.stats,
                                            statsAvailable: inputs.statsAvailable,
                                            connections: inputs.connections, online: inputs.online)
            apply(graph, TopologyModel.layout(graph), first: first)
        }
    }

    @MainActor
    private func apply(_ graph: TopologyGraph, _ layout: TopologyLayout, first: Bool) {
        self.graph = graph
        self.layout = layout
        loaded = true
        if let initial = initialSelection, graph.node(initial) != nil {
            selectedID = initial
            initialSelection = nil
        } else if let selectedID, graph.node(selectedID) == nil {
            self.selectedID = nil
        }
        if first { fit() }
    }

    private func fit() {
        guard viewport.width > 40, viewport.height > 40, layout.size.width > 0, layout.size.height > 0 else {
            zoom = 1; pan = .zero
            return
        }
        let next = min(1.1, max(0.25, min((viewport.width - 28) / layout.size.width,
                                         (viewport.height - 28) / layout.size.height)))
        zoom = next
        pan = CGSize(width: (viewport.width - layout.size.width * next) / 2,
                     height: (viewport.height - layout.size.height * next) / 2)
        didInitialFit = true
    }

    // MARK: Toolbar

    private var toolbar: some View {
        HStack(spacing: 8) {
            Image(systemName: "point.3.connected.trianglepath.dotted").foregroundStyle(.secondary)
            Text(L("连接拓扑")).font(.headline)
            Text(L("只读")).font(.caption2).foregroundStyle(.secondary)
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(Color.secondary.opacity(0.12), in: Capsule())
            TextField(L("搜索主机、代理或隧道"), text: $query)
                .textFieldStyle(.roundedBorder).frame(width: 190)
                .focused($searchFocused)
                .onExitCommand { if query.isEmpty { selectedID = nil } else { query = "" } }
                .accessibilityIdentifier("topology-search")
            Picker("", selection: $kindFilter) {
                Text(L("全部类型")).tag(TopologyNode.Kind?.none)
                ForEach(TopologyNode.Kind.allCases) { kind in
                    Text(kind.title).tag(Optional(kind))
                }
            }
            .labelsHidden().frame(width: 104)
            .accessibilityIdentifier("topology-kind-filter")
            Picker("", selection: $stateFilter) {
                ForEach(TopologyStateFilter.allCases) { filter in
                    Text(filter.title).tag(filter)
                }
            }
            .labelsHidden().frame(width: 136)
            .accessibilityIdentifier("topology-state-filter")
            Spacer()
            if computing {
                ProgressView().controlSize(.small).accessibilityIdentifier("topology-computing")
            }
            Button { didInitialFit = true; zoom = max(0.25, zoom / 1.2) } label: { Image(systemName: "minus.magnifyingglass") }
                .help(L("缩小")).accessibilityLabel(L("缩小")).accessibilityIdentifier("topology-zoom-out")
            Text("\(Int((zoom * 100).rounded()))%").font(.caption.monospacedDigit()).frame(width: 42)
                .accessibilityIdentifier("topology-zoom-label")
            Button { didInitialFit = true; zoom = min(2.5, zoom * 1.2) } label: { Image(systemName: "plus.magnifyingglass") }
                .help(L("放大")).accessibilityLabel(L("放大")).accessibilityIdentifier("topology-zoom-in")
            Button(L("适应"), systemImage: "arrow.up.left.and.arrow.down.right") { fit() }
                .help(L("适应窗口")).accessibilityIdentifier("topology-fit")
            Button(L("恢复"), systemImage: "arrow.counterclockwise") {
                fit()
                selectedID = nil
            }
            .help(L("恢复初始视图")).accessibilityIdentifier("topology-reset")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(.bar)
    }

    // MARK: Canvas

    private var canvas: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                Color(nsColor: .textBackgroundColor)
                Canvas { context, _ in
                    for edge in graph.edges {
                        guard let a = layout.point(edge.from), let b = layout.point(edge.to) else { continue }
                        let rect = nodeRect(a)
                        let rectB = nodeRect(b)
                        let start = TopologyGeometry.borderPoint(center: rect.center, toward: rectB.center, size: rect.size)
                        let end = TopologyGeometry.borderPoint(center: rectB.center, toward: rect.center, size: rectB.size)
                        let p1 = screen(start), p2 = screen(end)
                        let dim = edgeDimmed(edge)
                        var path = Path()
                        path.move(to: p1)
                        path.addLine(to: p2)
                        let selectedEdge = selectedID == edge.from || selectedID == edge.to
                        let color = edgeColor(edge.kind).opacity(dim ? 0.18 : (selectedEdge ? 1 : 0.7))
                        context.stroke(path, with: .color(color),
                                       style: StrokeStyle(lineWidth: selectedEdge ? 2 : 1.3,
                                                          dash: edge.kind == .proxy ? [5, 3]
                                                            : edge.kind == .tunnelVia ? [2, 3] : []))
                        // Arrow head at the target end, pointing along the edge.
                        let angle = atan2(p2.y - p1.y, p2.x - p1.x)
                        let tip = p2
                        let left = CGPoint(x: tip.x - 8 * cos(angle - .pi / 6), y: tip.y - 8 * sin(angle - .pi / 6))
                        let right = CGPoint(x: tip.x - 8 * cos(angle + .pi / 6), y: tip.y - 8 * sin(angle + .pi / 6))
                        var head = Path()
                        head.move(to: tip)
                        head.addLine(to: left)
                        head.addLine(to: right)
                        head.closeSubpath()
                        context.fill(head, with: .color(color))
                    }
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 1)
                    .onChanged { value in
                        didInitialFit = true
                        pan = CGSize(width: dragOrigin.width + value.translation.width,
                                     height: dragOrigin.height + value.translation.height)
                    }
                    .onEnded { _ in dragOrigin = pan })
                .simultaneousGesture(MagnificationGesture()
                    .onChanged { value in
                        didInitialFit = true
                        zoom = min(2.5, max(0.25, value))
                    })
                .accessibilityHidden(true)

                ForEach(graph.nodes) { node in
                    nodeView(node)
                        .frame(width: TopologyLayout.nodeSize.width * zoom,
                               height: TopologyLayout.nodeSize.height * zoom)
                        .position(screenCenter(node))
                        .accessibilityLabel(accessibilityLabel(node))
                        .accessibilityHint(L("点按查看节点详情"))
                        .accessibilityAddTraits(selectedID == node.id ? [.isSelected] : [])
                        .accessibilityIdentifier("topology-node-\(node.id)")
                }

                if !matchesAny {
                    Text(L("没有匹配的节点。清除搜索或筛选查看全部 \(graph.nodes.count) 个节点。"))
                        .font(.caption).foregroundStyle(.secondary)
                        .padding(8)
                        .background(.bar, in: RoundedRectangle(cornerRadius: 6))
                        .padding(12)
                        .accessibilityIdentifier("topology-no-match")
                }
                if !computing && !graph.online {
                    Label(L("daemon 离线：显示最后一次拓扑快照，节点连接状态未知。"), systemImage: "wifi.slash")
                        .font(.caption).foregroundStyle(.orange)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(.bar, in: RoundedRectangle(cornerRadius: 6))
                        .padding(12)
                        .accessibilityIdentifier("topology-offline")
                }
            }
            .clipped()
            .onAppear {
                viewport = geo.size
                if !didInitialFit && loaded && geo.size.width > 40 { fit() }
            }
            .onChange(of: geo.size) { _, size in
                viewport = size
                if !didInitialFit && loaded && size.width > 40 { fit() }
            }
        }
    }

    private func nodeRect(_ point: TopologyPoint) -> CGRect {
        CGRect(x: point.x, y: point.y, width: TopologyLayout.nodeSize.width, height: TopologyLayout.nodeSize.height)
    }

    private func screen(_ point: CGPoint) -> CGPoint {
        CGPoint(x: pan.width + point.x * zoom, y: pan.height + point.y * zoom)
    }

    private func screenCenter(_ node: TopologyNode) -> CGPoint {
        guard let point = layout.point(node.id) else { return .zero }
        return CGPoint(x: pan.width + CGFloat(point.x + TopologyLayout.nodeSize.width / 2) * zoom,
                       y: pan.height + CGFloat(point.y + TopologyLayout.nodeSize.height / 2) * zoom)
    }

    private func edgeColor(_ kind: TopologyEdge.Kind) -> Color {
        switch kind {
        case .jump: .blue
        case .proxy: .purple
        case .tunnel, .tunnelVia: .teal
        }
    }

    private func nodeMatches(_ node: TopologyNode) -> Bool {
        if let kindFilter, node.kind != kindFilter { return false }
        guard stateFilter.matches(node.runtime) else { return false }
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return true }
        let haystack = ([node.label, node.subtitle, node.id] + node.facts.flatMap { [$0.label, $0.value] })
            .joined(separator: " ")
        return haystack.localizedCaseInsensitiveContains(text)
    }

    private var matchesAny: Bool { graph.nodes.contains(where: nodeMatches) }

    private func edgeDimmed(_ edge: TopologyEdge) -> Bool {
        guard let from = graph.node(edge.from), let to = graph.node(edge.to) else { return true }
        return !nodeMatches(from) || !nodeMatches(to)
    }

    private func runtimeColor(_ runtime: TopologyRuntime) -> Color {
        switch runtime {
        case .connected, .active: .green
        case .reconnecting, .starting: .orange
        case .degraded, .failed: .red
        case .notConnected, .stopped: .secondary
        case .unknown: .gray
        }
    }

    private func nodeView(_ node: TopologyNode) -> some View {
        let matched = nodeMatches(node)
        let selected = selectedID == node.id
        return Button { selectedID = node.id } label: {
            HStack(spacing: 6) {
                Image(systemName: node.kind.systemImage)
                    .font(.system(size: 12))
                    .foregroundStyle(runtimeColor(node.runtime))
                VStack(alignment: .leading, spacing: 1) {
                    Text(node.label).font(.system(size: 11.5, weight: .semibold)).lineLimit(1)
                    Text("\(node.kind.title) · \(node.runtime.title)")
                        .font(.system(size: 9.5)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                if !node.missingReferences.isEmpty || node.inCycle {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10)).foregroundStyle(.orange)
                }
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(selected ? Color.accentColor
                                  : runtimeColor(node.runtime).opacity(node.runtime == .notConnected || node.runtime == .unknown ? 0.35 : 0.8),
                                  lineWidth: selected ? 2.5 : 1)
            )
            .opacity(matched ? 1 : 0.22)
        }
        .buttonStyle(.plain)
    }

    private func accessibilityLabel(_ node: TopologyNode) -> String {
        var parts = [L("\(node.kind.title)：\(node.label)"), node.runtime.title]
        if !node.missingReferences.isEmpty { parts.append(L("有缺失引用")) }
        if node.inCycle { parts.append(L("处于跳板循环")) }
        return parts.joined(separator: L("，"))
    }

    // MARK: Detail pane

    @ViewBuilder private var detailPane: some View {
        if let id = selectedID, let node = graph.node(id) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 6) {
                        Image(systemName: node.kind.systemImage)
                        Text(node.label).font(.headline).lineLimit(2)
                        Spacer()
                        Button { selectedID = nil } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).accessibilityLabel(L("关闭节点详情"))
                            .accessibilityIdentifier("topology-detail-close")
                    }
                    HStack(spacing: 6) {
                        Circle().fill(runtimeColor(node.runtime)).frame(width: 8, height: 8)
                        Text(L("\(node.kind.title) · 实际状态：\(node.runtime.title)"))
                            .font(.caption).foregroundStyle(.secondary)
                            .accessibilityIdentifier("topology-node-runtime")
                    }
                    if node.runtime == .notConnected {
                        Text(L("未建立保持连接，不代表主机离线或异常。"))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    if node.runtime == .unknown {
                        Text(L("当前无法确认实际连接状态；没有把它当作未连接或离线。"))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    Divider()
                    actions(node)
                    Divider()
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L("详情")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        ForEach(Array(node.facts.enumerated()), id: \.offset) { _, fact in
                            HStack(alignment: .top, spacing: 6) {
                                Text(fact.label).font(.caption2).foregroundStyle(.tertiary)
                                    .frame(width: 72, alignment: .leading)
                                Text(fact.value).font(.caption2).textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    if !relatedEdges(node).isEmpty {
                        Divider()
                        VStack(alignment: .leading, spacing: 4) {
                            Text(L("关联关系")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            ForEach(relatedEdges(node)) { edge in
                                Button {
                                    let other = edge.from == node.id ? edge.to : edge.from
                                    selectedID = other
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: "arrow.triangle.branch").font(.caption2)
                                        Text(edgeDescription(edge, from: node))
                                            .font(.caption2).multilineTextAlignment(.leading)
                                        Spacer(minLength: 0)
                                    }
                                }
                                .buttonStyle(.link)
                            }
                        }
                    }
                }
                .padding(12)
            }
            .background(Color(nsColor: .controlBackgroundColor))
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text(L("节点列表")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Text(L("选择一个节点查看详情；只读视图不会修改配置或建立连接。"))
                        .font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(graph.nodes.filter(nodeMatches)) { node in
                        Button {
                            selectedID = node.id
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: node.kind.systemImage).font(.caption2)
                                VStack(alignment: .leading, spacing: 0) {
                                    Text(node.label).font(.caption).lineLimit(1)
                                    Text("\(node.kind.title) · \(node.runtime.title)")
                                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer(minLength: 0)
                                Circle().fill(runtimeColor(node.runtime)).frame(width: 7, height: 7)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("topology-list-\(node.id)")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            }
            .background(Color(nsColor: .controlBackgroundColor))
        }
    }

    private func relatedEdges(_ node: TopologyNode) -> [TopologyEdge] {
        graph.edges.filter { $0.from == node.id || $0.to == node.id }
    }

    private func edgeDescription(_ edge: TopologyEdge, from node: TopologyNode) -> String {
        let otherID = edge.from == node.id ? edge.to : edge.from
        let other = graph.node(otherID)?.label ?? otherID
        if edge.from == node.id {
            return "\(edge.kind.forwardLabel) \(other)"
        }
        return L("\(edge.kind.title)：来自 \(other) → 当前节点")
    }

    @ViewBuilder private func actions(_ node: TopologyNode) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            switch node.kind {
            case .host:
                if let alias = node.alias {
                    if coordinator?.onOpenTerminal != nil || workspace.available {
                        Button(L("打开终端"), systemImage: "terminal") {
                            if let open = coordinator?.onOpenTerminal { open(alias) }
                            else { workspace.openTerminal(for: alias) }
                        }
                        .disabled(!workspace.available || !workspace.hosts.contains { $0.name == alias })
                        .accessibilityIdentifier("topology-open-terminal")
                    }
                    Button(L("定位主机"), systemImage: "sidebar.left") {
                        if let locate = coordinator?.onLocateHost { locate(alias) }
                        else { workspace.selected = alias }
                    }
                    .accessibilityIdentifier("topology-locate-host")
                    Button(L("打开执行窗口并预填目标"), systemImage: "play.rectangle") {
                        if let prefill = coordinator?.onOpenExecution { prefill(alias) }
                        else { workspace.execution.launch(host: alias) }
                    }
                    .disabled(!workspace.available)
                    .accessibilityIdentifier("topology-prefill-execution")
                    if graph.nodes.contains(where: { $0.kind == .tunnel && $0.alias == alias }) {
                        Button(L("查看相关隧道"), systemImage: "arrow.left.arrow.right") {
                            if let tunnels = coordinator?.onOpenTunnels { tunnels() }
                            else { workspace.activitySection = .tunnels }
                        }
                        .accessibilityIdentifier("topology-open-tunnels")
                    }
                    if node.jumpHost != nil {
                        Button(L("查看关联跳板机"), systemImage: "arrow.up.right") {
                            if let jump = node.jumpHost { selectedID = TopologyModel.hostID(jump) }
                        }
                        .accessibilityIdentifier("topology-open-jump")
                    }
                    if node.facts.contains(where: { $0.label == L("代理") }) {
                        Button(L("查看关联代理"), systemImage: "network") {
                            if let host = workspace.hosts.first(where: { $0.name == alias }),
                               let id = host.proxyId { selectedID = TopologyModel.proxyID(id) }
                        }
                        .accessibilityIdentifier("topology-open-proxy")
                    }
                }
            case .tunnel:
                if let alias = node.alias {
                    Button(L("定位所属主机"), systemImage: "server.rack") {
                        selectedID = TopologyModel.hostID(alias)
                    }
                    .accessibilityIdentifier("topology-tunnel-host")
                }
                if let via = node.viaHost {
                    Button(L("查看关联跳板机"), systemImage: "arrow.up.right") {
                        selectedID = TopologyModel.hostID(via)
                    }
                    .accessibilityIdentifier("topology-tunnel-via")
                }
                Button(L("打开隧道管理"), systemImage: "list.bullet") {
                    if let tunnels = coordinator?.onOpenTunnels { tunnels() }
                    else { workspace.activitySection = .tunnels }
                }
                .accessibilityIdentifier("topology-open-tunnels")
            case .proxy:
                let users = graph.nodes.filter { $0.kind == .host && $0.facts.contains { $0.label == L("代理") && $0.value.hasPrefix(node.label) } }
                if users.isEmpty {
                    Text(L("没有主机引用该代理。")).font(.caption2).foregroundStyle(.secondary)
                } else {
                    Text(L("引用该代理的主机")).font(.caption2).foregroundStyle(.secondary)
                    ForEach(users) { user in
                        Button(user.label) { selectedID = user.id }
                            .buttonStyle(.link)
                    }
                }
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Empty, legend, issues

    @ViewBuilder private var emptyState: some View {
        if !workspace.available {
            ContentUnavailableView {
                Label(L("daemon 离线"), systemImage: "wifi.slash")
            } description: {
                Text(graph.nodes.isEmpty && workspace.hosts.isEmpty
                     ? L("尚未取得拓扑快照。连接恢复后会显示最后一次主机、代理与隧道关系。")
                     : L("当前无法读取拓扑。"))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityIdentifier("topology-empty-offline")
        } else if !workspace.hostsLoaded {
            VStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(L("正在读取主机与拓扑…")).font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityIdentifier("topology-loading")
        } else {
            ContentUnavailableView(L("暂无拓扑节点"), systemImage: "point.3.connected.trianglepath.dotted",
                                   description: Text(workspace.hosts.isEmpty
                                                     ? L("还没有主机、代理或隧道。添加主机后拓扑会自动出现。")
                                                     : L("当前快照没有可显示的节点。")))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier("topology-empty")
        }
    }

    private var legendAndIssues: some View {
        VStack(alignment: .leading, spacing: 4) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    Text(L("图例")).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    ForEach(TopologyEdge.Kind.allCases, id: \.self) { kind in
                        HStack(spacing: 4) {
                            Rectangle().fill(edgeColor(kind)).frame(width: 16, height: 2)
                            Text(kind == .proxy ? L("\(kind.forwardLabel)（虚线）")
                                 : kind == .tunnelVia ? L("\(kind.forwardLabel)（点线）") : kind.forwardLabel)
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    Text(L("状态：")).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    runtimeLegend(.connected, L("已连接"))
                    runtimeLegend(.notConnected, L("未连接"))
                    runtimeLegend(.failed, L("异常"))
                    runtimeLegend(.unknown, L("未知"))
                }
            }
            if !graph.issues.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill").font(.caption2).foregroundStyle(.orange)
                        ForEach(graph.issues) { issue in
                            Button(issue.message) {
                                if let first = issue.nodeIDs.first { selectedID = first }
                            }
                            .buttonStyle(.plain).font(.caption2).foregroundStyle(.orange)
                            .accessibilityIdentifier("topology-issue-\(issue.kind.rawValue)")
                        }
                    }
                }
                .accessibilityIdentifier("topology-issues")
            }
            Text(L("箭头表示配置依赖方向：主机 → 跳板机 / 代理，主机 → 隧道，隧道 → 经跳板。节点边框与圆点表示当前实际连接状态，与配置关系分开显示。"))
                .font(.caption2).foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(.bar)
    }

    private func runtimeLegend(_ runtime: TopologyRuntime, _ label: String) -> some View {
        HStack(spacing: 3) {
            Circle().fill(runtimeColor(runtime)).frame(width: 7, height: 7)
            Text(label).font(.caption2).foregroundStyle(.secondary)
        }
    }
}

/// Sendable snapshot for off-main graph/layout computation.
private struct TopologyBuildInputs: Sendable {
    let hosts: [Host]
    let proxies: [HostProxy]
    let rules: [ForwardRule]
    let stats: [UUID: ForwardStats]
    let statsAvailable: Bool
    let connections: [Connection]
    let online: Bool
}

enum TopologyGeometry {
    /// Where a center-to-center line leaves a node's rectangle. Used for edge
    /// endpoints and arrow heads so lines do not hide under node cards.
    static func borderPoint(center: CGPoint, toward target: CGPoint, size: CGSize) -> CGPoint {
        let dx = target.x - center.x
        let dy = target.y - center.y
        guard dx != 0 || dy != 0 else { return center }
        let halfW = size.width / 2
        let halfH = size.height / 2
        let scaleX = dx == 0 ? Double.infinity : Double(halfW / abs(dx))
        let scaleY = dy == 0 ? Double.infinity : Double(halfH / abs(dy))
        let scale = min(scaleX, scaleY)
        return CGPoint(x: center.x + dx * scale, y: center.y + dy * scale)
    }
}

private extension CGRect {
    var center: CGPoint { CGPoint(x: midX, y: midY) }
}
