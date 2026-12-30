import Foundation

enum PortFieldValue: Equatable {
    case empty, invalidCharacters, outOfRange, valid(Int)

    init(_ text: String, range: ClosedRange<Int>) {
        if text.isEmpty {
            self = .empty
        } else if !text.utf8.allSatisfy({ (48...57).contains($0) }) {
            self = .invalidCharacters
        } else if let value = Int(text), range.contains(value) {
            self = .valid(value)
        } else {
            self = .outOfRange
        }
    }

    var number: Int? {
        if case let .valid(value) = self { return value }
        return nil
    }
}

struct HostDraft {
    enum CredentialChange: String, CaseIterable, Identifiable {
        case keep, replace, clear

        var id: Self { self }
        var label: String {
            switch self {
            case .keep: L("保留")
            case .replace: L("替换")
            case .clear: L("清除")
            }
        }

        func value(_ replacement: String) -> String? {
            switch self {
            case .keep: nil
            case .replace: replacement
            case .clear: ""
            }
        }
    }

    let original: Host?
    var profile: Host
    var port: String
    var passwordChange = CredentialChange.keep
    var passphraseChange = CredentialChange.keep
    var suPasswordChange = CredentialChange.keep
    var password = ""
    var passphrase = ""
    var suPassword = ""

    init(_ original: Host?) {
        self.original = original
        profile = original ?? Host(name: "", host: "", tags: [], group: "default", aiAllowed: true)
        port = profile.port.map(String.init) ?? ""
    }

    var portValue: PortFieldValue { PortFieldValue(port, range: 1...65_535) }

    var credentialsChanged: Bool {
        passwordChange != .keep || passphraseChange != .keep || suPasswordChange != .keep
    }

    mutating func clearSecretInputs() {
        password = ""
        passphrase = ""
        suPassword = ""
    }

    func acceptsPrivilegeState(_ state: HostPrivilegeState) -> Bool {
        original?.name == state.host && !state.revision.isEmpty
    }

    func privilegeWrite(for state: HostPrivilegeState?) -> (HostPrivilegeWritePlan, HostPrivilegeReplacement?)? {
        let action: HostPrivilegeUpdate.Action
        var replacement: HostPrivilegeReplacement?
        switch suPasswordChange {
        case .keep: action = .keep
        case .clear: action = .clear
        case .replace:
            guard !suPassword.isEmpty else { return nil }
            action = .replace
            replacement = HostPrivilegeReplacement(value: suPassword)
        }
        guard original != nil else {
            return action == .clear ? nil : (.create(action), replacement)
        }
        guard let state, acceptsPrivilegeState(state),
              action == .keep || state.suPassword != .unavailable else { return nil }
        let update = HostPrivilegeUpdate(expectedRevision: state.revision, suPassword: action)
        return (.update(update), replacement)
    }

    var hasUnsavedChanges: Bool {
        let baseline = HostDraft(original)
        return credentialsChanged || comparableProfile != baseline.comparableProfile
            || comparablePort != baseline.comparablePort
    }

    // A number entered differently can encode the same port. Keep invalid text
    // in the comparison so an unfinished port never disappears without warning.
    private var comparablePort: String {
        guard let value = portValue.number else { return port }
        return String(value)
    }

    private var comparableProfile: Host {
        var value = profile
        if value.tags?.isEmpty == true { value.tags = nil }
        if value.group == "default" { value.group = nil }
        if value.aiAllowed == true { value.aiAllowed = nil }
        let optionalText: [WritableKeyPath<Host, String?>] = [
            \.user, \.keyPath, \.env, \.role, \.owner, \.initCommand
        ]
        for field in optionalText where value[keyPath: field]?.isEmpty == true {
            value[keyPath: field] = nil
        }
        return value
    }

    var valid: Bool {
        !profile.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !profile.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (portValue == .empty || portValue.number != nil)
            && (passwordChange != .replace || !password.isEmpty)
            && (passphraseChange != .replace || !passphrase.isEmpty)
            && (suPasswordChange != .replace || !suPassword.isEmpty)
    }

    var write: HostWrite {
        var target = profile
        target.port = portValue.number
        return HostWrite(original: original, profile: target,
                         password: passwordChange.value(password), passphrase: passphraseChange.value(passphrase))
    }
}

enum HostEditorWriteState {
    case editable, saving, resultUnknown

    enum CloseAction {
        case close, confirmDiscard, waitForWrite
    }

    var allowsSave: Bool { self == .editable }

    func closeAction(for draft: HostDraft) -> CloseAction {
        switch self {
        case .editable: draft.hasUnsavedChanges ? .confirmDiscard : .close
        case .saving: .waitForWrite
        case .resultUnknown: .close
        }
    }
}
