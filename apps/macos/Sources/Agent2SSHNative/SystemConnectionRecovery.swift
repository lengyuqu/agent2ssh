import AppKit
import Network

enum SystemConnectionTrigger: Equatable {
    case wake
    case network

    var title: String {
        switch self {
        case .wake: L("唤醒后连接")
        case .network: L("网络变化后连接")
        }
    }
}

struct SystemConnectionRecovery<Snapshot: Hashable> {
    enum Phase: Equatable {
        case reconnecting
        case checking
        case incomplete
        case verified

        var title: String {
            switch self {
            case .reconnecting: L("正在重新连接服务")
            case .checking: L("正在核对服务状态")
            case .incomplete: L("服务状态核对未完成")
            case .verified: L("服务状态已核对")
            }
        }
    }

    let trigger: SystemConnectionTrigger
    private(set) var phase: Phase = .reconnecting
    private(set) var pass: UUID?
    private var outstanding = Set<Snapshot>()

    init(trigger: SystemConnectionTrigger) {
        self.trigger = trigger
    }

    var title: String { "\(trigger.title) · \(phase.title)" }

    mutating func reconnect() {
        outstanding.removeAll()
        pass = nil
        phase = .reconnecting
    }

    mutating func begin(_ snapshots: Set<Snapshot>) {
        guard phase == .reconnecting else { return }
        outstanding = snapshots
        pass = UUID()
        phase = .checking
    }

    mutating func record(_ snapshot: Snapshot, pass: UUID?, succeeded: Bool) {
        guard let pass, self.pass == pass, outstanding.contains(snapshot) else { return }
        if succeeded {
            outstanding.remove(snapshot)
            if outstanding.isEmpty {
                self.pass = nil
                phase = .verified
            }
        } else {
            phase = .incomplete
        }
    }
}

/// Observe system changes without changing system settings. The first path is
/// the baseline. An unavailable path is remembered and recovery runs when a
/// usable path appears, including when the original path becomes usable again.
@MainActor
final class SystemConnectionMonitor {
    private let notifications: NotificationCenter
    private let settle: Duration
    private var wakeObserver: (any NSObjectProtocol)?
    private var monitor: NWPathMonitor?
    private var lastPath: NWPath?
    private var task: Task<Void, Never>?
    private var pending: SystemConnectionTrigger?
    private var handler: ((SystemConnectionTrigger) -> Void)?

    init(notifications: NotificationCenter = NSWorkspace.shared.notificationCenter,
         settle: Duration = .milliseconds(350)) {
        self.notifications = notifications
        self.settle = settle
    }

    func start(observeNetwork: Bool = true, _ handler: @escaping (SystemConnectionTrigger) -> Void) {
        guard wakeObserver == nil else { return }
        self.handler = handler
        wakeObserver = notifications.addObserver(forName: NSWorkspace.didWakeNotification,
                                                  object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.schedule(.wake) }
        }
        if observeNetwork {
            let monitor = NWPathMonitor()
            self.monitor = monitor
            monitor.pathUpdateHandler = { [weak self, weak monitor] path in
                MainActor.assumeIsolated {
                    guard let self, let monitor, self.monitor === monitor else { return }
                    self.accept(path)
                }
            }
            monitor.start(queue: .main)
        }
    }

    func stop() {
        if let wakeObserver { notifications.removeObserver(wakeObserver) }
        wakeObserver = nil
        monitor?.cancel()
        monitor = nil
        lastPath = nil
        task?.cancel()
        task = nil
        pending = nil
        handler = nil
    }

    private func accept(_ path: NWPath) {
        let previous = lastPath
        lastPath = path
        guard let previous, previous != path else { return }
        networkPathChanged(usable: path.status == .satisfied)
    }

    func networkPathChanged(usable: Bool) {
        if usable {
            schedule(.network)
        } else if pending == .network {
            task?.cancel()
            task = nil
            pending = nil
        }
    }

    func schedule(_ trigger: SystemConnectionTrigger) {
        guard handler != nil else { return }
        if pending != .wake { pending = trigger }
        task?.cancel()
        task = Task { [weak self, settle] in
            do { try await Task.sleep(for: settle) } catch { return }
            guard let self, let pending else { return }
            self.pending = nil
            self.task = nil
            self.handler?(pending)
        }
    }
}
