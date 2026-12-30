import Foundation
import Observation

@MainActor @Observable
final class CredentialStore {
    // Managed validation is scoped to tasks and never uses the SSH login
    // prompt list or its answer route.
    let privilege = PrivilegeDesktopModel()

    private(set) var supported = false
    private(set) var canChangePassword = false
    private(set) var canUnlock = false
    private(set) var bindingID = UUID()
    private var remoteAccess: (@MainActor () -> Bool)?
    private(set) var status: CredentialStatus?
    private(set) var pending: [AuthenticationPrompt] = []
    enum AnswerState {
        case sending, delivered, expired, unknown

        var label: String {
            switch self {
            case .sending: L("正在发送")
            case .delivered: L("已提交")
            case .expired: L("已过期")
            case .unknown: L("待确认")
            }
        }
    }

    private(set) var answerStates: [String: AnswerState] = [:]
    private(set) var checkingStatus = false
    private(set) var unlocking = false
    private(set) var unlockMessage: String?
    private(set) var promptMessage: String?
    private(set) var promptReadFailed = false
    private(set) var revision: UUID?

    @ObservationIgnored private var daemon: Daemon?
    @ObservationIgnored private var unlockTask: Task<Void, Never>?
    @ObservationIgnored private var statusTask: Task<Void, Never>?
    @ObservationIgnored private var answerTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var refreshPromptAfterSubmission: Task<Void, Never>?

    func bind(_ daemon: Daemon, health: Health) {
        let supported = health.supportsCredentials
        if self.revision != health.revision || self.supported != supported || remoteAccess != nil {
            reset()
        }
        self.daemon = daemon
        self.revision = health.revision
        self.supported = supported
        self.canUnlock = supported
        self.canChangePassword = supported && health.supports("secrets.change-password")
        refresh()
    }

    func bindRegistered(_ daemon: Daemon, revision: UUID, access: @escaping @MainActor () -> Bool) {
        if self.daemon !== daemon || self.revision != revision || remoteAccess == nil {
            reset()
            unlockMessage = nil
            promptMessage = nil
            self.daemon = daemon
            self.revision = revision
            self.remoteAccess = access
            self.supported = true
        }
        refresh()
    }

    func reset() {
        if remoteAccess != nil {
            unlockMessage = nil
            promptMessage = nil
        } else {
            if unlocking { unlockMessage = L("解锁结果待确认，连接恢复后将重新读取状态。") }
            if !answerTasks.isEmpty { promptMessage = L("应答结果待确认，请查看原 SSH 操作。") }
        }
        bindingID = UUID()
        remoteAccess = nil
        revision = nil
        daemon = nil
        supported = false
        canChangePassword = false
        canUnlock = false
        status = nil
        pending = []
        answerStates = [:]
        promptReadFailed = false
        checkingStatus = false
        unlocking = false
        statusTask?.cancel()
        statusTask = nil
        unlockTask?.cancel()
        unlockTask = nil
        answerTasks.values.forEach { $0.cancel() }
        answerTasks = [:]
        refreshPromptAfterSubmission?.cancel()
        refreshPromptAfterSubmission = nil
    }

    var canRead: Bool { supported && (remoteAccess?() ?? true) }

    @discardableResult
    func invalidateRegisteredAccess(ifDenied error: any Error) -> Bool {
        guard remoteAccess != nil, let error = error as? DaemonError,
              error.status == 401 || error.status == 403 ||
                error.code == "remote_registry_changed" || error.code == "remote_instance_changed" else {
            return false
        }
        reset()
        return true
    }

    func refresh() {
        guard canRead, let daemon, let revision, !unlocking, statusTask == nil else { return }
        let binding = bindingID
        checkingStatus = true
        statusTask = Task { [weak self] in
            guard let self else { return }
            await self.readStatus(from: daemon, revision: revision, binding: binding)
            guard self.bindingID == binding, !Task.isCancelled else { return }
            self.statusTask = nil
            self.checkingStatus = false
        }
    }

    private func readStatus(from daemon: Daemon, revision: UUID, binding: UUID) async {
        guard canRead, bindingID == binding, !Task.isCancelled else { return }
        do {
            let current = try await daemon.get(CredentialStatus.self, "/secrets/status", revision: revision)
            guard canRead, bindingID == binding, !Task.isCancelled else { return }
            status = current
            if remoteAccess != nil { unlockMessage = nil }
        } catch {
            guard bindingID == binding, !Task.isCancelled else { return }
            if invalidateRegisteredAccess(ifDenied: error) { return }
            guard canRead else { return }
            status = nil
            if unlockMessage == nil { unlockMessage = L("凭据状态暂时无法确认，请刷新。") }
        }
    }

    func unlock(_ intent: UnlockIntent, password: String) {
        guard canUnlock, let daemon, let revision, status?.intent == intent, !unlocking else { return }
        let binding = bindingID
        statusTask?.cancel()
        statusTask = nil
        checkingStatus = false
        unlocking = true
        unlockMessage = nil
        unlockTask = Task { [weak self] in
            guard let self else { return }
            let message: String?
            do {
                let result = try await daemon.post(CredentialStatus.self, "/secrets/unlock",
                                                   body: UnlockCredentials(intent: intent, password: password),
                                                   revision: revision, timeout: 30)
                message = result.migrationWarning == nil ? nil : L("凭据库已解锁，迁移现有明文凭据时出现问题。")
            } catch let error as DaemonError where error.status == 400 && error.kind == .response {
                message = L("无法使用该主密码打开凭据库，请检查后重试。")
            } catch let error as DaemonError where error.status == 409 && error.kind == .response {
                message = L("凭据库状态已变化，正在重新确认。")
            } catch {
                message = L("解锁结果待确认，正在重新读取凭据状态。")
            }
            guard self.bindingID == binding, !Task.isCancelled else { return }
            self.unlockMessage = message
            await self.readStatus(from: daemon, revision: revision, binding: binding)
            guard self.bindingID == binding, !Task.isCancelled else { return }
            self.unlocking = false
            self.unlockTask = nil
        }
    }

    func changePassword(_ password: String) {
        guard canChangePassword, let daemon, let revision, status?.unlocked == true, !unlocking else { return }
        let binding = bindingID
        statusTask?.cancel()
        statusTask = nil
        checkingStatus = false
        unlocking = true
        unlockMessage = nil
        unlockTask = Task { [weak self] in
            guard let self else { return }
            let message: String
            do {
                _ = try await daemon.post(CredentialStatus.self, "/secrets/change-password",
                                          body: ChangeMasterPassword(newPassword: password),
                                          revision: revision, timeout: 30)
                message = L("主密码已更新。请重新加载仍使用旧凭据状态的客户端，必要时用新主密码解锁。")
            } catch let error as DaemonError where error.kind == .resultUnknown {
                message = L("改密结果待确认。正在刷新凭据状态。请用另一个已锁定的客户端核对新主密码，再决定是否重试。")
            } catch {
                message = error.localizedDescription
            }
            guard self.bindingID == binding, !Task.isCancelled else { return }
            self.unlockMessage = message
            await self.readStatus(from: daemon, revision: revision, binding: binding)
            guard self.bindingID == binding, !Task.isCancelled else { return }
            self.unlocking = false
            self.unlockTask = nil
        }
    }

    func pollPrompts() async {
        guard canRead, let daemon, let revision else { return }
        let binding = bindingID
        while !Task.isCancelled, canRead, bindingID == binding {
            await readPrompts(from: daemon, revision: revision, binding: binding)
            try? await Task.sleep(for: .milliseconds(750))
        }
    }

    private func readPrompts(from daemon: Daemon, revision: UUID, binding: UUID) async {
        guard canRead, bindingID == binding, !Task.isCancelled else { return }
        do {
            let current = try await daemon.get(AuthenticationPrompt.List.self, "/prompts/pending", revision: revision)
            guard canRead, bindingID == binding, !Task.isCancelled else { return }
            pending = current.pending.sorted { $0.nonce < $1.nonce }
            promptReadFailed = false
        } catch {
            guard bindingID == binding, !Task.isCancelled else { return }
            if invalidateRegisteredAccess(ifDenied: error) { return }
            guard canRead else { return }
            if remoteAccess != nil { pending = [] }
            promptReadFailed = true
        }
    }

    func answer(_ prompt: AuthenticationPrompt, value: String, binding: UUID) {
        let nonce = prompt.nonce
        guard canRead, bindingID == binding, let daemon, let revision, !promptReadFailed,
              !value.isEmpty, pending.contains(prompt), answerStates[nonce] == nil else { return }
        answerStates[nonce] = .sending
        promptMessage = nil
        answerTasks[nonce] = Task { [weak self] in
            guard let self, self.bindingID == binding, !Task.isCancelled else { return }
            guard self.canRead else {
                self.answerStates.removeValue(forKey: nonce)
                self.answerTasks.removeValue(forKey: nonce)
                return
            }
            let state: AnswerState
            let message: String
            do {
                let reply = try await daemon.post(AuthenticationPrompt.Receipt.self, "/prompts/respond",
                                                  body: AuthenticationPrompt.Answer(nonce: nonce, answer: value),
                                                  revision: revision)
                if reply.nonce == nonce && reply.status == "responded" {
                    state = .delivered
                    message = L("已提交应答。请查看原 SSH 操作的结果。")
                } else {
                    state = .unknown
                    message = L("应答结果待确认，请查看原 SSH 操作。")
                }
            } catch let error as DaemonError where error.status == 404 && error.kind == .response {
                state = .expired
                message = L("该提示已过期或已被处理。")
            } catch {
                guard self.bindingID == binding, !Task.isCancelled else { return }
                if self.invalidateRegisteredAccess(ifDenied: error) { return }
                state = .unknown
                message = L("应答结果待确认，请查看原 SSH 操作。")
            }
            guard self.bindingID == binding, !Task.isCancelled else { return }
            self.answerStates[nonce] = state
            if self.canRead { self.promptMessage = message }
            self.answerTasks.removeValue(forKey: nonce)
            self.refreshPromptAfterSubmission?.cancel()
            self.refreshPromptAfterSubmission = Task {
                await self.readPrompts(from: daemon, revision: revision, binding: binding)
            }
        }
    }
}
