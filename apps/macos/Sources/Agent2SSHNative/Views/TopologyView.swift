import AppKit
import SwiftUI

// MARK: - Window coordinator

/// The single read-only topology window. Like the other tool windows it is a
/// singleton that does not touch the main window's layout or terminal focus.
@MainActor @Observable
final class TopologyCoordinator {
    @ObservationIgnored private weak var workspace: Workspace?
    @ObservationIgnored private var controller: TopologyWindowController?
    @ObservationIgnored var onLocateHost: ((String) -> Void)?
    @ObservationIgnored var onOpenTerminal: ((String) -> Void)?
    @ObservationIgnored var onOpenExecution: ((String) -> Void)?
    @ObservationIgnored var onOpenTunnels: (() -> Void)?
    @ObservationIgnored var onOpenActivity: (() -> Void)?
    @ObservationIgnored var onOpenProxyManagement: (() -> Void)?
    private(set) var reveal: Reveal?

    struct Reveal: Equatable {
        let id = UUID()
        let scope: TopologyNavigationScope
        let destination: TopologyNavigationDestination
    }

    init() {}

    func attach(_ workspace: Workspace) { self.workspace = workspace }

    func navigate(_ request: TopologyNavigationRequest, in workspace: Workspace,
                  from scope: TopologyNavigationScope) -> TopologyNavigationIssue? {
        guard self.workspace === workspace, workspace.isPresentedService else { return .snapshotChanged }
        switch TopologyModel.navigation(request, in: workspace, from: scope) {
        case .failure(let issue): return issue
        case .success(let destination):
            let open: (() -> Void)?
            switch destination {
            case .activity: open = onOpenActivity
            case .proxy: open = onOpenProxyManagement
            case .tunnels: open = onOpenTunnels
            }
            guard let open else { return .destinationUnavailable }
            reveal = Reveal(scope: scope, destination: destination)
            open()
            return nil
        }
    }

    func showTunnels(_ target: TopologyTunnelTarget, from scope: TopologyNavigationScope) {
        reveal = Reveal(scope: scope, destination: .tunnels(target))
    }

    func clearReveal() { reveal = nil }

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
    private let placement: AuxiliaryWindowPlacement

    init(workspace: Workspace, coordinator: TopologyCoordinator,
         selecting nodeID: String?, kind: TopologyNode.Kind?, query: String?) {
        self.workspace = workspace
        self.coordinator = coordinator
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 720),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = L("连接拓扑 — Agent2SSH")
        window.minSize = NSSize(width: 520, height: 520)
        window.isReleasedWhenClosed = false
        let root = TopologyView(workspace: workspace, coordinator: coordinator,
                                initialSelection: nodeID, initialKind: kind, initialQuery: query ?? "")
        window.contentView = NSHostingView(rootView: root.nativeAppTheme())
        placement = AuxiliaryWindowPlacement(window: window, kind: .topology)
        super.init(window: window)
        shouldCascadeWindows = false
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
        guard let coordinator else { return }
        NotificationCenter.default.post(name: .topologySelectRequest, object: coordinator,
                                        userInfo: ["nodeID": nodeID])
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) { placement.finishFullScreenTransition() }
    func windowDidFailToExitFullScreen(_ window: NSWindow) { placement.finishFullScreenTransition() }

    func windowWillClose(_ notification: Notification) {
        placement.close()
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
        case .idle: runtime == .notConnected || runtime == .stopped || runtime == .reuseIdle
        case .problem: runtime.isProblem || runtime == .reconnecting
        case .unknown: runtime == .unknown
        }
    }
}

struct TopologyView: View {
    let workspace: Workspace
    var coordinator: TopologyCoordinator?
    var navigateRemote: ((RemoteTopologyDestination, TopologyNavigationScope) -> TopologyNavigationIssue?)?
    @State private var initialSelection: String?
    @State private var initialKind: TopologyNode.Kind?
    @State private var initialQuery: String

    @State private var graph = TopologyGraph(nodes: [], edges: [], issues: [], online: false, statsAvailable: false)
    @State private var graphInputs: TopologyBuildInputs?
    private var graphScope: TopologyNavigationScope? { graphInputs?.scope }

    private var graphVisible: Bool {
        guard !graph.nodes.isEmpty else { return false }
        let current = signature
        guard let access = current.remoteAccess else { return true }
        return access == graphInputs?.remoteAccess && graphScope == current.scope
            && graphInputs?.routes == current.routes
    }
    @State private var navigationIssue: TopologyNavigationIssue?
    @State private var layout = TopologyLayout(positions: [:], columns: [:], size: (320, 200))
    @State private var loaded = false
    @State private var selectedID: String?
    @State private var query = ""
    @State private var kindFilter: TopologyNode.Kind?
    @State private var stateFilter: TopologyStateFilter = .all
    @State private var zoom: CGFloat = 1
    @State private var pan: CGSize = .zero
    @State private var dragOrigin: CGSize = .zero
    @State private var pinchOrigin: CGFloat?
    @State private var viewport: CGSize = .zero
    @State private var computing = false
    @State private var followsFit = true
    @State private var generation = UUID()
    @FocusState private var searchFocused: Bool

    init(workspace: Workspace, coordinator: TopologyCoordinator? = nil,
         initialSelection: String? = nil, initialKind: TopologyNode.Kind? = nil, initialQuery: String = "",
         navigateRemote: ((RemoteTopologyDestination, TopologyNavigationScope) -> TopologyNavigationIssue?)? = nil) {
        self.workspace = workspace
        self.coordinator = coordinator
        self.navigateRemote = navigateRemote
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
            if let navigationIssue {
                Label(navigationIssue.message, systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .accessibilityIdentifier("topology-navigation-message")
            }
            if !graphVisible {
                if workspace.remoteServiceName != nil && workspace.available {
                    ProgressView(L("加载中")).frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilityIdentifier("topology-loading")
                } else {
                    emptyState
                }
            } else {
                GeometryReader { geometry in
                    let narrow = geometry.size.width < 730
                    let arrangement = narrow ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
                    arrangement {
                        canvas
                        Divider()
                        detailPane.frame(width: narrow ? nil : 300,
                                         height: narrow ? max(132, geometry.size.height * 0.34) : nil)
                    }
                }
            }
            Divider()
            if graphVisible { legendAndIssues }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if workspace.remoteServiceName == nil {
                let scope = ModuleNavigationScope(workspace, host: selectedID.flatMap(graph.node)?.alias)
                RelatedNavigation(source: .topology, workspace: workspace) { module in
                    ModuleNavigationRequest(module: module, scope: scope).send()
                }
            }
        }
        .background(NativeAppColors.canvas)
        .task(id: signature) { await recompute() }
        .onAppear {
            refreshWorkspace()
            // Tunnel counters and states are polled through the existing
            // read-only TunnelStore poll while the topology window is visible.
            if workspace.remoteServiceName == nil { workspace.tunnels.startPolling() }
        }
        .task(id: workspace.remoteServiceName == nil ? nil : workspace.remoteOverviewAuditAvailable) {
            guard workspace.remoteServiceName != nil else { return }
            guard workspace.remoteOverviewAuditAvailable else { return }
            while !Task.isCancelled {
                workspace.refreshTopology()
                do { try await Task.sleep(for: .seconds(6)) } catch { return }
            }
        }
        .onDisappear { workspace.tunnels.stopPolling() }
        .onReceive(NotificationCenter.default.publisher(for: .topologySelectRequest)) { note in
            guard let sender = note.object as? TopologyCoordinator, sender === coordinator,
                  let id = note.userInfo?["nodeID"] as? String else { return }
            if graph.node(id) != nil { selectedID = id }
            else { navigationIssue = .snapshotChanged }
        }
        .onChange(of: selectedID) { _, id in
            if id != nil { navigationIssue = nil }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("topology-view")
    }

    /// A graph snapshot excludes tunnel traffic counters, which the detail
    /// pane reads directly while the graph remains in place.
    private var signature: TopologyBuildInputs {
        let remote = workspace.remoteServiceName != nil
        let access = remote ? TopologyRegisteredAccess(workspace) : nil
        let tunnels = access?.tunnels ?? true
        return TopologyBuildInputs(
            scope: TopologyNavigationScope(workspace), hosts: workspace.hosts, proxies: workspace.topologyProxies,
            rules: tunnels ? workspace.tunnels.rules : [], stats: tunnels ? workspace.tunnels.stats : [:],
            statsAvailable: tunnels && workspace.tunnels.capability == .live,
            connections: !remote || workspace.connectionsLoaded ? workspace.connections : [],
            online: workspace.available, connectionsKnown: workspace.connectionsLoaded,
            terminalCounts: workspace.topologyTerminalCounts, daemon: workspace.topologyDaemonFacts,
            routes: workspace.remoteTopologyRoutes, remoteAccess: access)
    }

    private func refreshWorkspace() {
        workspace.refreshTopology()
    }

    /// Builds the graph and its layout. Large graphs are computed off the main
    /// thread; a generation token drops a result that arrived after a newer
    /// snapshot. Selection and viewport survive every refresh.
    @MainActor
    private func recompute() async {
        let inputs = signature
        let token = UUID()
        generation = token
        if inputs.hosts.count > 200 || inputs.rules.count > 200 {
            computing = true
            let result = await Task.detached(priority: .userInitiated) { inputs.build() }.value
            guard generation == token, !Task.isCancelled else { return }
            computing = false
            guard inputs == signature else { return }
            apply(result.0, result.1, inputs: inputs)
        } else {
            computing = false
            let result = inputs.build()
            apply(result.0, result.1, inputs: inputs)
        }
    }

    @MainActor
    private func apply(_ graph: TopologyGraph, _ layout: TopologyLayout, inputs: TopologyBuildInputs) {
        let changedScope = graphInputs.map {
            $0.scope != inputs.scope || $0.remoteAccess != inputs.remoteAccess
        } ?? false
        let selectedAlias = selectedID.flatMap(self.graph.node)?.alias
        let routeChanged = selectedAlias.map { graphInputs?.routes[$0] != inputs.routes[$0] } ?? false
        self.graph = graph
        graphInputs = inputs
        self.layout = layout
        loaded = true
        if changedScope || routeChanged {
            initialSelection = nil
            if selectedID != nil { navigationIssue = .snapshotChanged }
            selectedID = nil
        }
        if let initial = initialSelection, graph.node(initial) != nil {
            selectedID = initial
            initialSelection = nil
        } else if let selectedID, graph.node(selectedID) == nil {
            self.selectedID = nil
            if initialSelection == nil { navigationIssue = .snapshotChanged }
        }
        if followsFit { fit() }
    }

    private func fit() {
        followsFit = true
        guard viewport.width > 40, viewport.height > 40, layout.size.width > 0, layout.size.height > 0 else {
            zoom = 1; pan = .zero
            return
        }
        let next = TopologyGeometry.fittedScale(
            canvas: viewport, content: CGSize(width: layout.size.width, height: layout.size.height))
        zoom = next
        pan = CGSize(width: (viewport.width - layout.size.width * next) / 2,
                     height: (viewport.height - layout.size.height * next) / 2)
        dragOrigin = pan
    }

    // MARK: Toolbar

    private var toolbar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                toolbarTitle
                searchFilters
                Spacer(minLength: 0)
                zoomControls
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    toolbarTitle
                    Spacer(minLength: 0)
                    zoomControls
                }
                searchFilters
            }
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(NativeAppColors.chrome)
    }

    private var toolbarTitle: some View {
        HStack(spacing: 6) {
            Label(L("连接拓扑"), systemImage: "point.3.connected.trianglepath.dotted")
                .font(.headline)
            Text(L("只读")).font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func kindTitle(_ kind: TopologyNode.Kind) -> String {
        if kind == .daemon, workspace.remoteServiceName != nil { return L("登记服务") }
        return kind.title
    }

    private var searchFilters: some View {
        HStack(spacing: 8) {
            TextField(L("搜索拓扑节点"), text: $query)
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 150, idealWidth: 190, maxWidth: 240)
                .focused($searchFocused)
                .onExitCommand { if query.isEmpty { selectedID = nil } else { query = "" } }
                .accessibilityIdentifier("topology-search")
            Picker("", selection: $kindFilter) {
                Text(L("全部类型")).tag(TopologyNode.Kind?.none)
                ForEach(TopologyNode.Kind.allCases) { kind in
                    Text(kindTitle(kind)).tag(Optional(kind))
                }
            }
            .labelsHidden().frame(width: 104)
            .accessibilityLabel(L("全部类型"))
            .accessibilityIdentifier("topology-kind-filter")
            Picker("", selection: $stateFilter) {
                ForEach(TopologyStateFilter.allCases) { filter in
                    Text(filter.title).tag(filter)
                }
            }
            .labelsHidden().frame(width: 136)
            .accessibilityLabel(L("全部状态"))
            .accessibilityIdentifier("topology-state-filter")
        }
    }

    private var zoomControls: some View {
        HStack(spacing: 8) {
            if computing {
                ProgressView().controlSize(.small).accessibilityIdentifier("topology-computing")
            }
            Button { setZoom(zoom / 1.2) } label: { Image(systemName: "minus.magnifyingglass") }
                .help(L("缩小")).accessibilityLabel(L("缩小")).accessibilityIdentifier("topology-zoom-out")
            Text("\(Int((zoom * 100).rounded()))%").font(.caption.monospacedDigit()).frame(width: 42)
                .accessibilityIdentifier("topology-zoom-label")
            Button { setZoom(zoom * 1.2) } label: { Image(systemName: "plus.magnifyingglass") }
                .help(L("放大")).accessibilityLabel(L("放大")).accessibilityIdentifier("topology-zoom-in")
            Button(L("适应"), systemImage: "arrow.up.left.and.arrow.down.right") { fit() }
                .help(L("适应窗口")).accessibilityIdentifier("topology-fit")
            Button(L("恢复"), systemImage: "arrow.counterclockwise") {
                fit()
                selectedID = nil
            }
            .help(L("恢复初始视图")).accessibilityIdentifier("topology-reset")
        }
    }

    private func setZoom(_ requested: CGFloat) {
        let next = min(2.5, max(0.001, requested))
        let center = CGPoint(x: viewport.width / 2, y: viewport.height / 2)
        let ratio = next / zoom
        pan = CGSize(width: center.x - (center.x - pan.width) * ratio,
                     height: center.y - (center.y - pan.height) * ratio)
        dragOrigin = pan
        zoom = next
        followsFit = false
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
                                                          dash: edgeDash(edge.kind)))
                        // Arrow head at the target end, pointing along the edge.
                        let angle = atan2(p2.y - p1.y, p2.x - p1.x)
                        let tip = p2
                        let length = min(8, max(2, 10 * zoom))
                        let left = CGPoint(x: tip.x - length * cos(angle - .pi / 6),
                                           y: tip.y - length * sin(angle - .pi / 6))
                        let right = CGPoint(x: tip.x - length * cos(angle + .pi / 6),
                                            y: tip.y - length * sin(angle + .pi / 6))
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
                        followsFit = false
                        pan = CGSize(width: dragOrigin.width + value.translation.width,
                                     height: dragOrigin.height + value.translation.height)
                    }
                    .onEnded { _ in dragOrigin = pan })
                .simultaneousGesture(MagnificationGesture()
                    .onChanged { value in
                        let initial = pinchOrigin ?? zoom
                        pinchOrigin = initial
                        setZoom(initial * value)
                    }
                    .onEnded { _ in pinchOrigin = nil })
                .accessibilityHidden(true)

                ForEach(graph.nodes) { node in
                    nodeView(node)
                        .frame(width: TopologyLayout.nodeSize.width, height: TopologyLayout.nodeSize.height)
                        .scaleEffect(zoom)
                        .position(screenCenter(node))
                        .accessibilityLabel(accessibilityLabel(node))
                        .accessibilityHint(L("点按查看节点详情"))
                        .accessibilityAddTraits(selectedID == node.id ? [.isSelected] : [])
                        .accessibilityIdentifier("topology-node-\(node.id)")
                }

                if graph.nodes.count == 1, graph.online, workspace.hostsLoaded {
                    Text(workspace.remoteServiceName == nil
                         ? L("当前仅有本地 daemon。配置主机、代理或隧道后会显示在拓扑中。")
                         : L("此登记服务暂无可见的主机、代理或隧道。"))
                        .font(.caption).padding(8)
                        .background(NativeAppColors.chrome, in: RoundedRectangle(cornerRadius: 6))
                        .padding(12)
                        .accessibilityIdentifier("topology-daemon-only")
                } else if !matchesAny {
                    Text(L("没有匹配的节点。清除搜索或筛选查看全部 \(graph.nodes.count) 个节点。"))
                        .font(.caption).foregroundStyle(.secondary)
                        .padding(8)
                        .background(NativeAppColors.chrome, in: RoundedRectangle(cornerRadius: 6))
                        .padding(12)
                        .accessibilityIdentifier("topology-no-match")
                }
                if !computing && !graph.online {
                    Label(L("daemon 离线：显示最后一次拓扑快照，节点连接状态未知。"), systemImage: "wifi.slash")
                        .font(.caption).foregroundStyle(.orange)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(NativeAppColors.chrome, in: RoundedRectangle(cornerRadius: 6))
                        .padding(12)
                        .accessibilityIdentifier("topology-offline")
                }
            }
            .clipped()
            .onAppear {
                viewport = geo.size
                if followsFit && loaded && geo.size.width > 40 { fit() }
            }
            .onChange(of: geo.size) { _, size in
                viewport = size
                if followsFit && loaded && size.width > 40 { fit() }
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
        case .managedHost: .secondary
        case .jump: .blue
        case .proxy: .purple
        case .tunnel, .tunnelVia: .teal
        case .tunnelTarget: .indigo
        }
    }

    private func edgeDash(_ kind: TopologyEdge.Kind) -> [CGFloat] {
        switch kind {
        case .proxy, .tunnelTarget: [5, 3]
        case .tunnelVia: [2, 3]
        default: []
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
        case .online, .connected, .active: .green
        case .reuseConnecting, .reconnecting, .starting: .orange
        case .reuseActive, .reuseIdle: .cyan
        case .offline, .degraded, .failed: .red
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
                    Text("\(kindTitle(node.kind)) · \(node.runtime.title)")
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
        var parts = [L("\(kindTitle(node.kind))：\(node.label)"), node.runtime.title]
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
                        Text(L("\(kindTitle(node.kind)) · 实际状态：\(node.runtime.title)"))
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
                        ForEach(Array(detailFacts(node).enumerated()), id: \.offset) { _, fact in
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
                                    Text("\(kindTitle(node.kind)) · \(node.runtime.title)")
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

    private func detailFacts(_ node: TopologyNode) -> [TopologyFact] {
        guard node.kind == .tunnel, graph.online, graph.statsAvailable,
              let id = UUID(uuidString: String(node.id.dropFirst(TopologyModel.tunnelPrefix.count))),
              let stats = workspace.tunnels.stats[id] else { return node.facts }
        return node.facts + [
            TopologyFact(label: L("连接数"), value: String(stats.connections)),
            TopologyFact(label: L("流量"), value: "↑\(stats.bytesTx) B · ↓\(stats.bytesRx) B")
        ]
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

    private func navigate(_ request: TopologyNavigationRequest) {
        guard let graphScope else {
            navigationIssue = .snapshotChanged
            return
        }
        if let navigateRemote {
            guard let inputs = currentRemoteInputs() else { return }
            switch TopologyModel.navigation(request, in: workspace, from: graphScope) {
            case .failure(let issue):
                navigationIssue = issue
            case .success(let destination):
                if case .proxy(let proxy) = destination, !inputs.proxies.contains(proxy) {
                    navigationIssue = .snapshotChanged
                } else if case .tunnels(let target) = destination,
                          let frozen = target.frozenRules, !frozen.allSatisfy(inputs.rules.contains) {
                    navigationIssue = .snapshotChanged
                } else {
                    navigationIssue = navigateRemote(.link(destination), graphScope)
                }
            }
        } else if let coordinator {
            navigationIssue = coordinator.navigate(request, in: workspace, from: graphScope)
        } else {
            navigationIssue = .destinationUnavailable
        }
    }

    private func currentRemoteInputs() -> TopologyBuildInputs? {
        guard let graphInputs, workspace.available, workspace.isPresentedService,
              graphInputs.scope == TopologyNavigationScope(workspace),
              graphInputs.remoteAccess == signature.remoteAccess,
              graphInputs.routes == workspace.remoteTopologyRoutes
        else {
            navigationIssue = .snapshotChanged
            return nil
        }
        return graphInputs
    }

    private func openRemoteHost(_ action: RemoteTopologyHostAction, alias: String) {
        guard let inputs = currentRemoteInputs(), let navigateRemote else { return }
        guard let route = inputs.routes[alias], route == workspace.remoteTopologyRoutes[alias] else {
            navigationIssue = .snapshotChanged
            return
        }
        navigationIssue = navigateRemote(.host(action, alias: alias, route: route), inputs.scope)
    }

    private func withCurrentNode(host: String? = nil, tunnel: String? = nil, _ action: () -> Void) {
        guard workspace.isPresentedService, graphScope == TopologyNavigationScope(workspace),
              host.map({ alias in workspace.hosts.contains { $0.name == alias } }) ?? true,
              tunnel.map({ id in workspace.tunnels.rules.contains { TopologyModel.tunnelID($0.id) == id } }) ?? true
        else {
            navigationIssue = .snapshotChanged
            return
        }
        navigationIssue = nil
        action()
    }

    private func openTunnels(host: String? = nil, tunnel: String? = nil) {
        if let navigateRemote {
            guard let inputs = currentRemoteInputs() else { return }
            let rules = inputs.rules.filter { rule in
                if let host { return rule.host == host }
                return tunnel == TopologyModel.tunnelID(rule.id)
            }
            let address = host ?? tunnel.flatMap(graph.node)?.label ?? ""
            let target = TopologyTunnelTarget(nodeID: tunnel ?? TopologyModel.hostID(address), address: address,
                                              ruleIDs: rules.map(\.id), unavailableCount: 0, frozenRules: rules)
            guard !rules.isEmpty, target.matches(workspace.tunnels.rules) == Set(target.ruleIDs),
                  rules.allSatisfy({ inputs.routes[$0.host] != nil &&
                      inputs.routes[$0.host] == workspace.remoteTopologyRoutes[$0.host] }) else {
                navigationIssue = .tunnelsUnavailable
                return
            }
            navigationIssue = navigateRemote(.link(.tunnels(target)), inputs.scope)
            return
        }
        withCurrentNode(host: host, tunnel: tunnel) {
            coordinator?.clearReveal()
            if let tunnels = coordinator?.onOpenTunnels { tunnels() }
            else { workspace.activitySection = .tunnels }
        }
    }

    @ViewBuilder private func actions(_ node: TopologyNode) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            switch node.kind {
            case .host:
                if let alias = node.alias {
                    if coordinator?.onOpenTerminal != nil || workspace.available {
                        Button(L("打开终端"), systemImage: "terminal") {
                            if navigateRemote != nil {
                                openRemoteHost(.terminal, alias: alias)
                                return
                            }
                            withCurrentNode(host: alias) {
                                if let open = coordinator?.onOpenTerminal { open(alias) }
                                else { workspace.openTerminal(for: alias) }
                            }
                        }
                        .disabled(!workspace.available || !workspace.hosts.contains { $0.name == alias }
                                  || (navigateRemote != nil && !workspace.canOpenRemoteTopologyTerminal(alias)))
                        .accessibilityIdentifier("topology-open-terminal")
                    }
                    Button(L("定位主机"), systemImage: "sidebar.left") {
                        if navigateRemote != nil {
                            openRemoteHost(.locate, alias: alias)
                            return
                        }
                        withCurrentNode(host: alias) {
                            if let locate = coordinator?.onLocateHost { locate(alias) }
                            else { workspace.selected = alias }
                        }
                    }
                    .disabled(navigateRemote != nil && graphInputs?.routes[alias] == nil)
                    .accessibilityIdentifier("topology-locate-host")
                    Button(L("打开执行窗口并预填目标"), systemImage: "play.rectangle") {
                        if navigateRemote != nil {
                            openRemoteHost(.execute, alias: alias)
                            return
                        }
                        withCurrentNode(host: alias) {
                            if let prefill = coordinator?.onOpenExecution { prefill(alias) }
                            else { workspace.execution.launch(host: alias) }
                        }
                    }
                    .disabled(!workspace.available || (navigateRemote != nil &&
                        (!NavigationModule.execute.isAvailable(in: workspace) || graphInputs?.routes[alias] == nil)))
                    .accessibilityIdentifier("topology-prefill-execution")
                    if graph.nodes.contains(where: { $0.kind == .tunnel && $0.alias == alias }) {
                        Button(L("查看相关隧道"), systemImage: "arrow.left.arrow.right") {
                            openTunnels(host: alias)
                        }
                        .accessibilityIdentifier("topology-open-tunnels")
                    }
                    if let jump = node.jumpHost, graph.node(TopologyModel.hostID(jump)) != nil, jump != alias {
                        Button(L("查看关联跳板机"), systemImage: "arrow.up.right") {
                            selectedID = TopologyModel.hostID(jump)
                        }
                        .accessibilityIdentifier("topology-open-jump")
                    }
                    if let proxy = graph.edges.first(where: { $0.from == node.id && $0.kind == .proxy }) {
                        Button(L("查看关联代理"), systemImage: "network") {
                            selectedID = proxy.to
                        }
                        .accessibilityIdentifier("topology-open-proxy")
                    }
                }
            case .tunnel:
                if let alias = node.alias, graph.node(TopologyModel.hostID(alias)) != nil {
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
                    openTunnels(tunnel: node.id)
                }
                .accessibilityIdentifier("topology-open-tunnels")
            case .proxy:
                Button(L("打开代理管理"), systemImage: "network") {
                    navigate(.proxy(nodeID: node.id))
                }
                .disabled(navigateRemote != nil && !workspace.remoteManagementSupported)
                .accessibilityIdentifier("topology-open-proxy-management")
                let users = graph.edges.filter { $0.kind == .proxy && $0.to == node.id }
                    .compactMap { graph.node($0.from) }
                if users.isEmpty {
                    Text(L("没有主机引用该代理。")).font(.caption2).foregroundStyle(.secondary)
                } else {
                    Text(L("引用该代理的主机")).font(.caption2).foregroundStyle(.secondary)
                    ForEach(users) { user in
                        Button(user.label) { selectedID = user.id }
                            .buttonStyle(.link)
                            .accessibilityIdentifier("topology-proxy-host-\(user.id)")
                    }
                }
            case .daemon:
                Button(L("打开活动"), systemImage: "waveform.path") { navigate(.activity) }
                    .accessibilityIdentifier("topology-open-activity")
            case .endpoint:
                Button(L("查看相关隧道"), systemImage: "arrow.left.arrow.right") {
                    navigate(.endpoint(nodeID: node.id, address: node.label))
                }
                .accessibilityIdentifier("topology-open-endpoint-tunnels")
                ForEach(graph.tunnels(targeting: node.id)) { tunnel in
                    Button("\(tunnel.label) · \(tunnel.alias ?? "")") { selectedID = tunnel.id }
                        .buttonStyle(.link)
                        .accessibilityIdentifier("topology-related-\(tunnel.id.replacingOccurrences(of: ":", with: "-"))")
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
                            Path { path in
                                path.move(to: CGPoint(x: 0, y: 3))
                                path.addLine(to: CGPoint(x: 20, y: 3))
                            }
                            .stroke(edgeColor(kind), style: StrokeStyle(lineWidth: 2, dash: edgeDash(kind)))
                            .frame(width: 20, height: 6)
                            Text(kind.forwardLabel)
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    Text(L("状态：")).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    runtimeLegend(.connected, L("已保持连接"))
                    runtimeLegend(.reuseActive, L("自动复用"))
                    runtimeLegend(.active, L("监听中"))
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
        .background(NativeAppColors.chrome)
    }

    private func runtimeLegend(_ runtime: TopologyRuntime, _ label: String) -> some View {
        HStack(spacing: 3) {
            Circle().fill(runtimeColor(runtime)).frame(width: 7, height: 7)
            Text(label).font(.caption2).foregroundStyle(.secondary)
        }
    }
}

/// Sendable snapshot for off-main graph/layout computation.
private struct TopologyRegisteredAccess: Sendable, Equatable {
    let management: Bool
    let tunnels: Bool
    let terminal: Bool

    @MainActor init(_ workspace: Workspace) {
        management = workspace.remoteManagementSupported
        tunnels = workspace.remoteOperationsSupported
        terminal = workspace.remoteAllowsTerminal
    }
}

private struct TopologyBuildInputs: Sendable, Equatable {
    let scope: TopologyNavigationScope
    let hosts: [Host]
    let proxies: [HostProxy]
    let rules: [ForwardRule]
    let stats: [UUID: ForwardStats]
    let statsAvailable: Bool
    let connections: [Connection]
    let online: Bool
    let connectionsKnown: Bool
    let terminalCounts: [String: Int]
    let daemon: TopologyDaemonFacts
    let routes: [String: RemoteEditorRoutePayload]
    let remoteAccess: TopologyRegisteredAccess?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.scope == rhs.scope && lhs.remoteAccess == rhs.remoteAccess && lhs.routes == rhs.routes && lhs.hosts == rhs.hosts && lhs.proxies == rhs.proxies && lhs.rules == rhs.rules
            && lhs.online == rhs.online && lhs.connectionsKnown == rhs.connectionsKnown
            && lhs.statsAvailable == rhs.statsAvailable && lhs.terminalCounts == rhs.terminalCounts
            && lhs.daemon.address == rhs.daemon.address && lhs.daemon.version == rhs.daemon.version
            && lhs.daemon.pid == rhs.daemon.pid && (lhs.online || lhs.daemon.lastOnlineAt == rhs.daemon.lastOnlineAt)
            && lhs.connectionFacts == rhs.connectionFacts && lhs.listenerFacts == rhs.listenerFacts
    }

    private var connectionFacts: [ConnectionFacts] {
        connections.map { ConnectionFacts(host: $0.host, connected: $0.connected, healthy: $0.healthy,
                                          reconnecting: $0.reconnecting, error: $0.lastError, reuse: $0.autoReuse) }
    }

    private var listenerFacts: [UUID: ListenerFacts] {
        stats.mapValues { ListenerFacts(state: $0.state, port: $0.listeningPort) }
    }

    private struct ConnectionFacts: Equatable {
        let host: String
        let connected: Bool
        let healthy: Bool
        let reconnecting: Bool
        let error: String?
        let reuse: Connection.AutoReuse?

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.host == rhs.host && lhs.connected == rhs.connected && lhs.healthy == rhs.healthy
                && lhs.reconnecting == rhs.reconnecting && lhs.error == rhs.error
                && lhs.reuse?.state == rhs.reuse?.state && lhs.reuse?.activeChannels == rhs.reuse?.activeChannels
                && lhs.reuse?.reusedChannels == rhs.reuse?.reusedChannels
        }
    }

    private struct ListenerFacts: Equatable {
        let state: ForwardStats.State
        let port: Int?
    }

    func build() -> (TopologyGraph, TopologyLayout) {
        let graph = TopologyModel.build(hosts: hosts, proxies: proxies, rules: rules, stats: stats,
                                        statsAvailable: statsAvailable, connections: connections, online: online,
                                        connectionsKnown: connectionsKnown, terminalCounts: terminalCounts, daemon: daemon)
        return (graph, TopologyModel.layout(graph))
    }
}

enum TopologyGeometry {
    static func fittedScale(canvas: CGSize, content: CGSize) -> CGFloat {
        min(1.1, max(1, canvas.width - 28) / max(1, content.width),
            max(1, canvas.height - 28) / max(1, content.height))
    }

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
