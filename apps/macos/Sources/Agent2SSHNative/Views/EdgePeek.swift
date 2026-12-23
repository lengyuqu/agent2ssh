import AppKit
import SwiftUI

/// The timing window the spec gives a peek: rest ~260 ms before it appears, and
/// ~380 ms of grace after the pointer leaves so moving from the handle into the
/// panel does not dismiss it. Both directions are cancellable, so sweeping the
/// pointer across an edge never flashes a panel.
enum PeekTiming {
    static let revealDelay: Duration = .milliseconds(260)
    static let closeGrace: Duration = .milliseconds(380)
}

/// The peek's state machine, separated from the view so the four timings are
/// testable without a pointer. A `nil` phase is "idle".
@MainActor @Observable
final class PeekController {
    enum Phase: Equatable { case pending, shown, closing }

    private(set) var phase: Phase?
    /// The edge whose panel is (or is about to be) on screen.
    private(set) var edge: LayoutEdge?
    @ObservationIgnored private var task: Task<Void, Never>?

    var isShown: Bool { phase == .shown }

    /// The pointer entered a trigger area. Waiting `PeekTiming.revealDelay`
    /// before showing is what stops a sweep from flashing the panel.
    func enter(_ edge: LayoutEdge) {
        // Already showing this edge, or already counting down to it.
        if self.edge == edge, phase == .pending || phase == .shown { return }
        cancel()
        self.edge = edge
        phase = .pending
        task = Task { [weak self] in
            try? await Task.sleep(for: PeekTiming.revealDelay)
            guard let self, !Task.isCancelled, self.phase == .pending, self.edge == edge else { return }
            self.phase = .shown
        }
    }

    /// The pointer left the trigger area. A grace period follows, so a pointer
    /// travelling from the handle into the panel stays inside the window.
    func leave() {
        guard phase != nil else { return }
        cancel()
        phase = .closing
        let closing = edge
        task = Task { [weak self] in
            try? await Task.sleep(for: PeekTiming.closeGrace)
            guard let self, !Task.isCancelled, self.phase == .closing, self.edge == closing else { return }
            self.hide()
        }
    }

    /// The pointer reached the panel: cancel any pending close.
    func hold() {
        guard phase == .closing else { return }
        cancel()
        phase = .shown
    }

    /// Opens the panel immediately for an explicit tap or accessibility action,
    /// bypassing the hover delay.
    func openNow(_ edge: LayoutEdge) {
        cancel()
        self.edge = edge
        phase = .shown
    }

    func hide() {
        cancel()
        phase = nil
        edge = nil
    }

    /// Pinning commits the region, so the peek itself is done.
    func pinned() { hide() }

    private func cancel() {
        task?.cancel()
        task = nil
    }
}

/// Which edge the pointer is resting near.
enum LayoutEdge: String, CaseIterable, Sendable {
    case leading, trailing, top, bottom

    /// The region a peek on this edge reveals, in preference order.
    var regions: [LayoutRegion] {
        switch self {
        case .leading: [.side, .hosts]
        case .trailing: [.review, .gate]
        case .top: [.nav, .tabs, .tools]
        case .bottom: [.foot, .files, .queue]
        }
    }

    var title: String {
        switch self {
        case .leading: L("主机")
        case .trailing: L("审批")
        case .top: L("导航与标签")
        case .bottom: L("状态与文件")
        }
    }
}

/// A thin handle that appears when the pointer rests near a window edge.
///
/// A peek is a rendering decision only: it never writes a preference, never
/// moves focus, and never changes the terminal's size. Only "固定" commits.
struct EdgePeekHandle: View {
    let edge: LayoutEdge
    let layout: LayoutPreferences
    let controller: PeekController
    let pin: (LayoutRegion) -> Void
    /// Regions that are hidden *for display* even though their preference is
    /// on — the width-driven fold. Without this the leading handle disappears at
    /// a narrow window, exactly where a folded sidebar most needs a way back.
    var foldedForDisplay: Set<LayoutRegion> = []
    @State private var hovering = false

    private var hiddenRegions: [LayoutRegion] {
        edge.regions.filter { !layout.visible($0) || foldedForDisplay.contains($0) }
    }

    var body: some View {
        if !hiddenRegions.isEmpty {
            Capsule()
                .fill(Color.secondary.opacity(hovering ? 0.55 : 0.28))
                .frame(width: edge == .top || edge == .bottom ? 34 : 3,
                       height: edge == .top || edge == .bottom ? 3 : 34)
                .padding(edgePadding)
                .contentShape(Rectangle().inset(by: -6))
                .onHover { inside in
                    hovering = inside
                    guard layout.profile.edgePreview else { return }
                    if inside { controller.enter(edge) } else { controller.leave() }
                }
                .onTapGesture { controller.openNow(edge) }
                .help(L("靠近此处可临时查看\(edge.title)"))
                .accessibilityLabel(L("临时查看\(edge.title)"))
                .accessibilityIdentifier("edge-peek-\(edge.rawValue)")
                // The keyboard path the spec keeps available even with the
                // edge preview switched off: the handle is a button, not a
                // hover-only affordance.
                .accessibilityAction { controller.openNow(edge) }
        }
    }

    private var edgePadding: EdgeInsets {
        switch edge {
        case .leading: EdgeInsets(top: 0, leading: 2, bottom: 0, trailing: 0)
        case .trailing: EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 2)
        case .top: EdgeInsets(top: 2, leading: 0, bottom: 0, trailing: 0)
        case .bottom: EdgeInsets(top: 0, leading: 0, bottom: 2, trailing: 0)
        }
    }
}

/// The floating panel a peek reveals. It carries its own "固定" action so a
/// pointer-only user is never stuck, and it closes on leaving.
struct EdgePeekPanel: View {
    let edge: LayoutEdge
    let layout: LayoutPreferences
    let controller: PeekController
    let close: () -> Void
    let pin: (LayoutRegion) -> Void
    var foldedForDisplay: Set<LayoutRegion> = []

    private var regions: [LayoutRegion] {
        edge.regions.filter { !layout.visible($0) || foldedForDisplay.contains($0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(edge.title).font(.caption.weight(.semibold))
                Spacer()
                Button(L("关闭"), systemImage: "xmark") {
                    controller.hide()
                    close()
                }
                    .labelStyle(.iconOnly).buttonStyle(.plain)
                    .accessibilityLabel(L("关闭临时查看"))
            }
            ForEach(regions) { region in
                Button {
                    controller.pinned()
                    pin(region)
                } label: {
                    Label(L("固定\(region.title)"), systemImage: "pin")
                        .font(.caption)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("pin-\(region.rawValue)")
            }
            Text(L("移开即收回，固定后才保留。"))
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(10)
        .frame(width: 168, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.quaternary))
        .shadow(radius: 8, y: 3)
        // Entering the panel cancels the pending close; leaving it starts the
        // grace period again.
        .onHover { inside in
            if inside { controller.hold() } else { controller.leave() }
        }
        // A container, so the panel's id does not replace the ids of its own
        // controls.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("edge-peek-panel")
    }
}
