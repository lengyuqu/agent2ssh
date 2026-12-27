func dragTab(_ source: AXUIElement, to destination: AXUIElement) {
    let start = fixtureCenter(source), end = fixtureCenter(destination)
    func post(_ type: CGEventType, _ point: CGPoint) {
        foreground()
        CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point,
                mouseButton: .left)?.post(tap: .cghidEventTap)
        settleUI(0.045)
    }
    post(.mouseMoved, start)
    post(.leftMouseDown, start)
    for i in 1...20 {
        let progress = CGFloat(i) / 20
        post(.leftMouseDragged, CGPoint(x: start.x + progress * (end.x - start.x),
                                        y: start.y + progress * (end.y - start.y)))
    }
    settleUI()
    post(.leftMouseUp, end)
    settleUI(0.5)
}

func shell(_ label: String) {
    _ = until(label, timeout: 15) {
        byID("terminal").map(readText)?.contains("PTY-" + label) == true ? true : nil
    }
}

func reorderTabs(peer: Bool) {
    func open(_ name: String) {
        if peer { tap("remote-workflow-host-" + name) }
        else { tap("host-row-" + name); key(36) }
    }
    open("poc-b")
    shell(peer ? "remote-beta" : "beta")
    open("poc")
    shell(peer ? "peer" : "local")
    let first = "tab-poc-b-1", second = "tab-poc-1"
    guard fixtureCenter(wait(first)).x < fixtureCenter(wait(second)).x else { fail("Initial order") }
    dragTab(wait(second), to: wait(first))
    _ = until("moved tab") {
        fixtureCenter(wait(second)).x < fixtureCenter(wait(first)).x ? true : nil
    }
    shell(peer ? "peer" : "local")
    tap(first)
    shell(peer ? "remote-beta" : "beta")
}

setbuf(stdout, nil)
AXUIElementSetMessagingTimeout(app, 1.5)
_ = wait("host-row-poc")
settleUI(0.65)
if phase != "tab-order" && phase != "peer-scope" { usePeer() }
switch phase {
case "tab-order", "peer-tab-order":
    reorderTabs(peer: phase.hasPrefix("peer-"))
case "peer-overview":
    key(19, [.maskCommand, .maskControl])
    _ = wait("overview-value-hosts")
    tap("overview-refresh")
    _ = wait("overview")
case "peer-events":
    key(25, [.maskCommand, .maskControl])
    _ = wait("activity-list")
    checkpoint("listening")
    _ = wait("activity-gate_changed")
    tap("activity-filter-toggle")
    setText("activity-search", "broker-only")
    _ = wait("activity-no-match")
    setText("activity-search", "selected-only")
    _ = wait("activity-gate_changed")
case "peer-scope":
    tap("remote-workflow-picker")
    tap("remote-workflow-select-restricted")
    _ = wait("remote-workflow-host-poc")
    ensureAbsent("remote-workflow-host-poc-b")
    key(25, [.maskCommand, .maskControl])
    ensureAbsent("activity-gate_changed")
default:
    fail("Unknown phase")
}
print("PASS", phase)
