import Foundation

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
    var password = ""
    var passphrase = ""

    init(_ original: Host?) {
        self.original = original
        profile = original ?? Host(name: "", host: "", tags: [], group: "default", aiAllowed: true)
        port = profile.port.map(String.init) ?? ""
    }

    var credentialsChanged: Bool { passwordChange != .keep || passphraseChange != .keep }

    var valid: Bool {
        !profile.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !profile.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (port.isEmpty || (UInt16(port) ?? 0) > 0)
            && (passwordChange != .replace || !password.isEmpty)
            && (passphraseChange != .replace || !passphrase.isEmpty)
    }

    var write: HostWrite {
        var target = profile
        target.port = Int(port)
        return HostWrite(original: original, profile: target,
                         password: passwordChange.value(password), passphrase: passphraseChange.value(passphrase))
    }
}
