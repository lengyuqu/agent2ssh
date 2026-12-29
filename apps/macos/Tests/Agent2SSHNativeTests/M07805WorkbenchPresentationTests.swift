import SwiftUI
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct M07805WorkbenchPresentationTests {
    @Test func taskStatesUseDistinctSymbolsAndMatchTheVisibleStatus() {
        let rows: [(SharedTask, WorkbenchStatus)] = [
            (task("queued"), .pending),
            (task("waiting_approval"), .waitingApproval),
            (task("running"), .active),
            (task("unknown", finished: true), .unconfirmed),
            (task("failed", finished: true), .failed),
            (task("succeeded", finished: true), .completed)
        ]
        #expect(rows.allSatisfy { WorkbenchStatus(task: $0.0) == $0.1 })
        #expect(Set(rows.map { WorkbenchStatus(task: $0.0).symbol }).count == rows.count)
        #expect(Set(rows.map { $0.0.presentationStatusTitle }).count == rows.count)
    }

    @Test func uncertaintyOverridesTerminalStatusAndAppearsInTheMatchingCount() {
        let failed = task("failed", finished: true)
        let uncertainFailure = task("failed", finished: true, outcomeUnknown: true)
        let timedOut = task("timed_out", finished: true)
        let completed = task("succeeded", finished: true)

        for row in [uncertainFailure, timedOut] {
            #expect(WorkbenchStatus(task: row) == .unconfirmed)
            #expect(row.presentationStatusTitle == L("结果待确认"))
        }
        let summary = InspectorTaskSummary([completed, uncertainFailure, timedOut, failed])
        #expect(summary.unconfirmed == [uncertainFailure, timedOut])
        #expect(summary.completed == [completed, failed])
    }

    @Test func approvalDecisionSubmissionStatesUseDistinctSymbols() {
        let succeeded = WorkbenchStatus(decision: .accepted)
        let failed = WorkbenchStatus(decision: .failed("fixture error"))
        let uncertain = WorkbenchStatus(decision: .unknown("fixture timeout"))
        #expect(succeeded == .completed)
        #expect(failed == .failed)
        #expect(uncertain == .unconfirmed)
        #expect(Set([succeeded.symbol, failed.symbol, uncertain.symbol]).count == 3)
    }

    @Test func previewOffersExpansionForWideOrMultilineCommands() {
        #expect(!WorkbenchCommandPreview.offersExpansion("printf ok"))
        #expect(WorkbenchCommandPreview.offersExpansion(String(repeating: "界", count: 100)))
        #expect(WorkbenchCommandPreview.offersExpansion("true\ntrue\ntrue\ntrue"))
    }

    @Test func systemReduceMotionDisablesScrollAnimation() {
        let defaultMotion = WorkbenchLocateScroll.transaction(reduceMotion: false)
        let reducedMotion = WorkbenchLocateScroll.transaction(reduceMotion: true)
        #expect(defaultMotion.animation != nil)
        #expect(!defaultMotion.disablesAnimations)
        #expect(reducedMotion.animation == nil)
        #expect(reducedMotion.disablesAnimations)
    }

    private func task(_ state: String, finished: Bool = false, outcomeUnknown: Bool = false) -> SharedTask {
        SharedTask(taskId: state, host: "fixture-host", source: "fixture-tool", command: "printf fixture",
                   status: state, finished: finished, dispatched: false, outcomeUnknown: outcomeUnknown,
                   stdoutBytes: 0, stderrBytes: 0)
    }
}
