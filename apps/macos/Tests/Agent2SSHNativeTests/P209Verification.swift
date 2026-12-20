import Foundation
import Testing
@testable import Agent2SSHNative

/// The review's failure, as a permanent regression: a control frame without an
/// `id` used to throw `keyNotFound`, which tore the stream down instead of
/// reporting how many events were lost.
@MainActor @Test func verifyLagFrameContinuation() throws {
    var parser = EventStreamParser()
    let text = "event: agent2ssh\ndata: {\"event_type\":\"event_bus_lagged\",\"skipped\":2,\"message\":\"lag\"}\n\nevent: agent2ssh\ndata: {\"id\":\"next\",\"event_type\":\"gate_changed\",\"data\":{}}\n\n"
    var followup = false
    var lagged: DaemonEvent?
    for byte in text.utf8 {
        guard let value = try parser.consume(byte) else { continue }
        if value.isLaggedNotice { lagged = value }
        if value.id == "next" { followup = true }
    }
    // The gap is visible with the daemon's own count…
    #expect(lagged?.skipped == 2)
    // …and the stream keeps consuming: the frame after it still arrives.
    #expect(followup, "漏事件提示之后的事件必须继续送达，而不是让流中断")
}

/// A lagged frame becomes a gap record carrying the count, and does not enter
/// the event feed as a pseudo-event.
@MainActor @Test func aLaggedFrameBecomesACountedGap() throws {
    let store = ReviewStore()
    var parser = EventStreamParser()
    let text = "event: agent2ssh\ndata: {\"event_type\":\"event_bus_lagged\",\"skipped\":7,\"message\":\"lag\"}\n\n"
    var events: [DaemonEvent] = []
    for byte in text.utf8 {
        if let value = try parser.consume(byte) { events.append(value) }
    }
    #expect(events.count == 1)
    let lagged = try #require(events.first)
    #expect(lagged.isLaggedNotice)
    #expect(lagged.skipped == 7)
    #expect(store.record(lagged), "缺口必须被记录")
    // The row is a gap, not an event: it carries the count where the UI can
    // show it, and it is not deduplicated away like a repeated event id.
    guard case let .gap(_, _, skipped) = store.activity.first else {
        Issue.record("缺口应记为 gap，实际 \(String(describing: store.activity.first))")
        return
    }
    #expect(skipped == 7)
}

/// An ordinary event without an id is still refused: accepting it would trade
/// the crash for silent duplicates.
@MainActor @Test func anOrdinaryEventStillRequiresAnID() {
    var parser = EventStreamParser()
    let text = "event: agent2ssh\ndata: {\"event_type\":\"gate_changed\",\"data\":{}}\n\n"
    var threw = false
    do {
        for byte in text.utf8 { _ = try parser.consume(byte) }
    } catch {
        threw = true
    }
    #expect(threw, "普通事件缺少 id 时仍应报错，否则无法去重")
}

/// A gap inferred from a broken stream has no count, and must not pretend to.
@MainActor @Test func anInferredGapHasNoCount() {
    let store = ReviewStore()
    store.markGap()
    guard case let .gap(_, _, skipped) = store.activity.first else {
        Issue.record("应为 gap")
        return
    }
    #expect(skipped == nil, "断流造成的空档没有可信数量，不得编造")
}
