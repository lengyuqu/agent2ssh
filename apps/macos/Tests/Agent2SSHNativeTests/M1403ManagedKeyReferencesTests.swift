import Foundation
import Testing
@testable import Agent2SSHNative

@MainActor
struct M1403ManagedKeyReferencesTests {
    private let keyPath = "/service/keys/fixture"
    private let symlink = "/service/links/work"

    private func host(_ alias: String, path: String) -> Agent2SSHNative.Host {
        Host(name: alias, host: "127.0.0.1", keyPath: path)
    }

    private func key(_ references: [ManagedKey.HostReference]?) -> ManagedKey {
        ManagedKey(name: "fixture", privatePath: keyPath, publicPath: keyPath + ".pub",
                   publicKey: "synthetic", keyType: "ed25519", createdAt: nil, hostReferences: references)
    }

    @Test func decodesAuthoritativeEmptySeparatelyFromLegacyResponse() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let base: [String: Any] = [
            "name": "fixture", "private_path": keyPath, "public_path": keyPath + ".pub",
            "public_key": "synthetic", "key_type": "ed25519"
        ]
        func decode(_ value: [String: Any]) throws -> ManagedKey {
            try decoder.decode(ManagedKey.self, from: JSONSerialization.data(withJSONObject: value))
        }
        let direct = host("direct", path: keyPath)
        let tilde = host("tilde", path: "~/keys/fixture")
        let other = host("other", path: "/other/keys/fixture")
        let old = try decode(base)
        #expect(old.hostReferences == nil)
        #expect(old.referenceAliases(in: [direct, tilde, other], remote: true) == ["direct"])
        let empty = try decode(base.merging(["host_references": []]) { _, new in new })
        #expect(empty.hostReferences?.isEmpty == true)
        #expect(empty.referenceAliases(in: [direct], remote: true).isEmpty)
        let current = try decode(base.merging([
            "host_references": [["alias": tilde.name, "key_path": tilde.keyPath!]]
        ]) { _, new in new })
        #expect(current.references(tilde, remote: true))
        #expect(!current.references(direct, remote: true))
    }

    @Test func draftUsesOnlyItsOwnSavedReferenceOrAnExactPath() {
        let original = host("shared", path: symlink)
        let managed = key([.init(alias: original.name, keyPath: symlink)])
        #expect(managed.references(original, remote: true))
        #expect(!managed.references(host("different", path: symlink), remote: true))
        #expect(!managed.references(host(original.name, path: "/other/keys/fixture"), remote: true))
        #expect(managed.matchesDraftPath(symlink, original: original, remote: true))
        #expect(!managed.matchesDraftPath(symlink, original: nil, remote: true))
        #expect(!managed.matchesDraftPath("~/keys/fixture", original: original, remote: true))
        #expect(managed.matchesDraftPath(keyPath, original: nil, remote: true))

        let reassigned = key([])
        #expect(reassigned.sameInventoryEntry(as: managed))
        #expect(!reassigned.references(original, remote: true))
        #expect(!reassigned.matchesDraftPath(symlink, original: original, remote: true))
    }

    @Test func referenceAndPickerContextRequireTheOriginalWorkspaceAndRevision() throws {
        let first = Workspace(), second = Workspace()
        let shared = host("shared", path: symlink)
        first.seedForTest(hosts: [shared], capabilities: ["keys.manage"])
        second.seedForTest(hosts: [shared], capabilities: ["keys.manage"])
        let target = HostReferenceTarget(workspace: first, alias: shared.name,
                                         source: .key(key([.init(alias: shared.name, keyPath: symlink)])))
        let context = try #require(ManagedKeyServiceContext(first))
        #expect(target.matches(first))
        #expect(context.matches(first))
        #expect(!target.matches(second))
        #expect(!context.matches(second))

        first.seedForTest(hosts: [shared], capabilities: ["keys.manage"])
        #expect(!target.matches(first))
        #expect(!context.matches(first))
        first.seedForTest(hosts: [shared])
        #expect(ManagedKeyServiceContext(first) == nil)
    }
}
