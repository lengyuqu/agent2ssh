import Foundation
import Testing
@testable import Agent2SSHNative

@Suite @MainActor struct M07503FilePaneDropTests {
    private let paneID = UUID()
    private let sessionID = UUID()
    private let revision = UUID()
    private let workspaceInstance = UUID()
    private let selected = [
        FileEntry(name: "报告.txt", kind: .regular, size: 10, modifiedUnix: 100),
        FileEntry(name: "空目录", kind: .directory, size: nil, modifiedUnix: 200),
    ]

    private func scope(local: String = "/local", remote: String = "/remote",
                       session: UUID? = nil, serviceInstance: UUID? = nil) -> FilePaneDrop.Scope {
        FilePaneDrop.Scope(paneID: paneID, sessionID: session ?? sessionID, revision: revision,
            workspaceInstance: serviceInstance ?? workspaceInstance, daemonInstance: "daemon",
            service: "test-service", localDirectory: Data(local.utf8), remoteDirectory: Data(remote.utf8),
            managed: false)
    }

    private func start(_ drop: FilePaneDrop, from side: FileSide = .local) throws -> FilePaneDrop.Gesture {
        let current = scope()
        let source = String(decoding: current.directory(side), as: UTF8.self)
        let destination = String(decoding: current.directory(side.other), as: UTF8.self)
        let payload = FileDragPayload(paneID: paneID, sessionID: sessionID, revision: revision,
            side: side, directory: source, destination: destination, names: selected.map(\.name), host: "host")
        let plan = FileTransferPlan(direction: side, source: source, destination: destination, entries: selected,
                                    replacing: [])
        return try #require(drop.begin(payload, plan: plan, scope: current))
    }

    @Test func oppositePaneAcceptsEmptyDirectoryAndUsesThePaneDirectory() throws {
        for side in FileSide.allCases {
            let drop = FilePaneDrop()
            let gesture = try start(drop, from: side)
            let destination = String(decoding: scope().directory(side.other), as: UTF8.self)
            let evaluation = FileDropEvaluator.evaluate(.init(payload: gesture.payload, targetPaneID: paneID,
                targetSessionID: sessionID, targetRevision: revision, targetSide: side.other,
                currentTargetDirectory: destination, sourceDirectory: gesture.payload.directory,
                sourceEntries: selected, sourceSettled: true, targetSettled: true, connected: true, running: false))
            guard case .accepted = evaluation else { Issue.record("Settled drop was refused"); return }

            // The pane-wide hit area supplies only a side, even
            // when there is no row under the pointer.
            drop.hover(side, current: scope())
            #expect(drop.hoveredSide == nil)
            #expect(drop.candidate(for: side, current: scope()) == nil)
            drop.hover(side.other, current: nil)
            #expect(drop.hoveredSide == nil)
            drop.hover(side.other, current: scope())
            #expect(drop.hoveredSide == side.other)
            let confirmation = try #require(drop.finish(gesture.id, to: side.other, current: scope()))
            #expect(drop.hoveredSide == nil)
            #expect(confirmation.payload.destination == destination)
            #expect(confirmation.payload.side == side)
        }
    }

    @Test func leavingAndCancellingClearPreviewAndRejectFurtherDelivery() throws {
        let drop = FilePaneDrop()
        let gesture = try start(drop)
        drop.hover(.remote, current: scope())
        drop.leave(.local)
        #expect(drop.hoveredSide == .remote)
        drop.leave(.remote)
        #expect(drop.hoveredSide == nil)
        #expect(drop.confirmation == nil)
        try #require(drop.finish(gesture.id, to: .remote, current: scope()) != nil)
        drop.cancel()
        #expect(drop.consumeConfirmation(gesture.id, current: scope()) == nil)
        #expect(drop.finish(gesture.id, to: .remote, current: scope()) == nil)
        #expect(drop.confirmation == nil)
    }

    @Test func lateDeliveryCannotReplaceAnotherGestureAndConfirmationIsOneShot() throws {
        let drop = FilePaneDrop()
        let first = try start(drop)
        drop.cancel()
        let second = try start(drop, from: .remote)
        #expect(drop.finish(first.id, to: .remote, current: scope()) == nil)
        #expect(drop.finish(second.id, to: .local, current: scope())?.id == second.id)
        #expect(drop.finish(second.id, to: .local, current: scope()) == nil)
        #expect(drop.consumeConfirmation(second.id, current: scope())?.id == second.id)
        #expect(drop.consumeConfirmation(second.id, current: scope()) == nil)
    }

    @Test func changingEitherDirectoryOrConnectionRevokesReceiptAndConfirmation() throws {
        let changes = [scope(local: "/other"), scope(remote: "/other"), scope(session: UUID()),
                       scope(serviceInstance: UUID()), nil]
        for changed in changes {
            let drop = FilePaneDrop()
            var gesture = try start(drop)
            #expect(drop.candidate(for: .remote, current: changed) == nil)
            #expect(drop.finish(gesture.id, to: .remote, current: changed) == nil)
            gesture = try start(drop)
            try #require(drop.finish(gesture.id, to: .remote, current: scope()) != nil)
            #expect(drop.consumeConfirmation(gesture.id, current: changed) == nil)
            gesture = try start(drop)
            try #require(drop.finish(gesture.id, to: .remote, current: scope()) != nil)
            #expect(drop.invalidate(unless: changed))
            #expect(drop.consumeConfirmation(gesture.id, current: scope()) == nil)
        }
    }

    @Test func changedSelectionCannotRewriteFrozenEntriesAndSameNameReplacementIsRefused() throws {
        let drop = FilePaneDrop()
        let gesture = try start(drop)
        try #require(drop.finish(gesture.id, to: .remote, current: scope()) != nil)
        let confirmation = try #require(drop.consumeConfirmation(gesture.id, current: scope()))

        let newSelection = [selected[1]]
        let revised = FileTransferPlan(direction: .local, source: "/local", destination: "/remote",
                                       entries: newSelection, replacing: [])
        #expect(!confirmation.matches(revised))
        #expect(confirmation.payload.names == selected.map(\.name))
        let replanned = FileTransferPlan(direction: .local, source: "/local", destination: "/remote",
                                         entries: selected, replacing: [selected[0].id])
        #expect(confirmation.matches(replanned))
        let changed = FileEntry(name: selected[0].name, kind: .regular, size: 11, modifiedUnix: 101)
        let replaced = FileTransferPlan(direction: .local, source: "/local", destination: "/remote",
                                        entries: [changed, selected[1]], replacing: [])
        #expect(!confirmation.matches(replaced))
    }

    @Test func onlyTheOriginGestureCanStageAnOppositePaneDrop() throws {
        let drop = FilePaneDrop()
        let gesture = try start(drop)
        #expect(drop.finish(UUID(), to: .remote, current: scope()) == nil)
        #expect(drop.finish(gesture.id, to: .local, current: scope()) == nil)
        #expect(drop.confirmation == nil)
    }
}
