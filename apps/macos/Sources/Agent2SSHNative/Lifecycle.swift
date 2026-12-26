import AppKit
import CryptoKit
import Observation
import SwiftUI

/// The application delegate is the only owner of the quit decision. A modal
/// prompt can run a nested event loop, including another quit or update request.
@MainActor
final class ExitProtection {
    private enum Phase { case idle, requestingUpdate, confirming, accepted, finished }
    private var phase = Phase.idle
    private var update: (@MainActor (Bool) -> Void)?
    var busy: Bool { phase != .idle }

    func requestUpdate(_ completion: @escaping @MainActor (Bool) -> Void, terminate: () -> Void) {
        guard !busy else { completion(false); return }
        phase = .requestingUpdate
        update = completion
        terminate()
    }

    func confirm(_ prompt: () -> Bool) -> NSApplication.TerminateReply {
        switch phase {
        case .accepted, .finished: return .terminateNow
        case .confirming: return .terminateCancel
        case .idle, .requestingUpdate: break
        }
        phase = .confirming
        if prompt() {
            phase = .accepted
            return .terminateNow
        }
        phase = .idle
        completeUpdate(false)
        return .terminateCancel
    }

    func finish(_ cleanup: () -> Void) {
        guard phase != .finished else { return }
        phase = .finished
        cleanup()
        completeUpdate(true)
    }

    private func completeUpdate(_ accepted: Bool) {
        let callback = update
        update = nil
        callback?(accepted)
    }
}

/// A direct launch can bypass Launch Services' normal reopen event. Scope
/// ownership to the canonical daemon profile, even for differently named
/// bundles. The kernel releases the lock on process exit, including a crash.
@MainActor
final class ProfileInstance: NSObject {
    private var descriptor: Int32 = -1
    private let reopen: @MainActor () -> Void
    private(set) var isDuplicate = false

    init(directory: URL?, reopen: @escaping @MainActor () -> Void) {
        self.reopen = reopen
        super.init()
        guard let directory else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            return
        }
        let path = directory.resolvingSymlinksInPath().path
        let digest = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        let name = Notification.Name("Agent2SSHNative.reopen." + digest)
        let center = DistributedNotificationCenter.default()
        center.addObserver(self, selector: #selector(receiveReopen), name: name, object: nil)
        let file = directory.appending(path: ".native-window.lock")
        descriptor = open(file.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return }
        if flock(descriptor, LOCK_EX | LOCK_NB) != 0, errno == EWOULDBLOCK {
            isDuplicate = true
            center.postNotificationName(name, object: nil, userInfo: nil, deliverImmediately: true)
        }
    }

    @objc private func receiveReopen() {
        if !isDuplicate { reopen() }
    }

    isolated deinit {
        DistributedNotificationCenter.default().removeObserver(self)
        if descriptor >= 0 { close(descriptor) }
    }
}

@MainActor @Observable
final class LifecyclePreferences {
    private struct Values: Codable {
        var keepRunning = false
        var showStatusItem = true
    }

    let directory: URL?
    private var values = Values()
    private(set) var saveError: String?

    init(directory: URL? = try? DaemonSettings().directory) {
        self.directory = directory
        if let file = directory?.appending(path: "native-lifecycle.json"),
           let data = try? Data(contentsOf: file),
           let saved = try? JSONDecoder().decode(Values.self, from: data) {
            values = saved
        }
    }

    var keepRunning: Bool {
        get { values.keepRunning }
        set { save(Values(keepRunning: newValue, showStatusItem: showStatusItem)) }
    }

    var showStatusItem: Bool {
        get { values.showStatusItem }
        set { save(Values(keepRunning: keepRunning, showStatusItem: newValue)) }
    }

    private func save(_ next: Values) {
        guard let directory else {
            saveError = L("无法保存窗口偏好。")
            return
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(next).write(to: directory.appending(path: "native-lifecycle.json"),
                                                 options: .atomic)
            values = next
            saveError = nil
        } catch {
            saveError = L("无法保存窗口偏好。")
        }
    }
}

struct LifecycleSettingsView: View {
    @Bindable var preferences: LifecyclePreferences

    var body: some View {
        Form {
            Section {
                Toggle(L("关闭主窗口后继续在后台运行"), isOn: $preferences.keepRunning)
                    .accessibilityIdentifier("lifecycle-keep-running")
                Text(L("后台运行时，终端和传输会继续。点击 Dock 图标可恢复主窗口。按 ⌘Q 退出。"))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section {
                Toggle(L("在菜单栏显示 Agent2SSH"), isOn: $preferences.showStatusItem)
                    .accessibilityIdentifier("lifecycle-status-item")
                Text(L("从菜单栏查看连接状态和待审批数量，或打开主窗口和设置。"))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error = preferences.saveError { Text(error).foregroundStyle(.red) }
        }
        .formStyle(.grouped)
    }
}

@MainActor
final class LifecycleStatusItem: NSObject {
    private weak var lifecycle: AppLifecycle?
    private var item: NSStatusItem?

    init(lifecycle: AppLifecycle) {
        self.lifecycle = lifecycle
        super.init()
        update()
    }

    func remove() {
        if let item { NSStatusBar.system.removeStatusItem(item) }
        item = nil
        lifecycle = nil
    }

    private func update() {
        guard let lifecycle else { return }
        withObservationTracking {
            if lifecycle.preferences.showStatusItem {
                if item == nil { item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength) }
                configure(lifecycle.workspace)
            } else if let item {
                NSStatusBar.system.removeStatusItem(item)
                self.item = nil
            }
        } onChange: { [weak self] in
            Task { @MainActor in self?.update() }
        }
    }

    private func configure(_ workspace: Workspace) {
        let count = workspace.approvals.count
        let online = workspace.available && workspace.eventStreamOnline
        let state = online ? L("在线") : L("离线")
        let description = "Agent2SSH · \(state) · \(L("\(count) 条待审批"))"
        let button = item?.button
        button?.image = NSImage(systemSymbolName: online ? "terminal" : "exclamationmark.triangle",
                                accessibilityDescription: description)
        button?.imagePosition = .imageLeading
        button?.title = count > 0 ? String(count) : ""
        button?.toolTip = description
        button?.setAccessibilityLabel(description)
        button?.setAccessibilityIdentifier("agent2ssh-status")
        let menu = NSMenu()
        menu.addItem(withTitle: description, action: nil, keyEquivalent: "")
        menu.addItem(.separator())
        add(L("显示主窗口"), action: #selector(show), to: menu)
        add(L("前往待审批"), action: #selector(approvals), to: menu)
        add(L("设置"), action: #selector(settings), to: menu)
        menu.addItem(.separator())
        add(L("退出 Agent2SSH"), action: #selector(quit), to: menu)
        item?.menu = menu
    }

    private func add(_ title: String, action: Selector, to menu: NSMenu) {
        menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
    }

    @objc private func show() { lifecycle?.showMainWindow() }
    @objc private func approvals() {
        show()
        lifecycle?.showApprovals?()
    }
    @objc private func settings() {
        show()
        lifecycle?.openSettings?()
    }
    @objc private func quit() { NSApp.terminate(nil) }
}
