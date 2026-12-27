import Foundation

struct NativeBuildInfo: Sendable {
    static let current = NativeBuildInfo(info: Bundle.main.infoDictionary ?? [:])

    let version: String
    let build: String
    let revision: String?
    let dirty: Bool

    init(info: [String: Any]) {
        version = info["CFBundleShortVersionString"] as? String ?? "—"
        build = info["CFBundleVersion"] as? String ?? "—"
        revision = (info["Agent2SSHSourceRevision"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        dirty = info["Agent2SSHSourceDirty"] as? Bool ?? false
    }

    var revisionLabel: String {
        guard let revision else { return L("未知") }
        return dirty ? L("\(revision)（含本地修改）") : revision
    }
}
