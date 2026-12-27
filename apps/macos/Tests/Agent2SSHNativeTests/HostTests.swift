import Foundation
import Testing
@testable import Agent2SSHNative

@Test func hostDraftPreservesTheReadModelAndOmitsSecretsIndependently() throws {
    let stored = Data("""
      {"name":"a/b +#","host":"::1","user":"u","port":2222,"key_path":"/keys/u",
       "password":"redacted-on-daemon","passphrase":"redacted-on-daemon","jump_host":"gateway",
       "proxy_id":"p","risk_override":"medium","tags":["one, two","three"],"group":"g",
       "env":"dev","role":"db","owner":"ops","init_command":"cd /tmp && pwd","ai_allowed":false}
      """.utf8)
    let host = try Daemon.decode(Host.self, from: stored)
    var draft = HostDraft(host)
    draft.profile.name = "renamed"
    draft.passwordChange = .clear
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let output = try #require(JSONSerialization.jsonObject(with: encoder.encode(draft.write)) as? [String: Any])
    #expect(output["intent"] as? String == "update")
    #expect(output["original_name"] as? String == host.name)
    var actual = try #require(output["host"] as? [String: Any])
    #expect(actual.removeValue(forKey: "password") as? String == "")
    #expect(actual["passphrase"] == nil)
    let expected = try #require(output["expected"] as? [String: Any])
    #expect(expected["password"] == nil && expected["passphrase"] == nil)
    actual["name"] = host.name
    let roundTrip = try Daemon.decode(Host.self, from: JSONSerialization.data(withJSONObject: actual))
    #expect(roundTrip == host)
    #expect(roundTrip.aiAllowed == false)
    #expect(roundTrip.tags == ["one, two", "three"])
    #expect(DaemonSettings.pathSegment(host.name) == "a%2Fb%20%2B%23")
    #expect(host.canDeleteOverHTTP)
    // Every alias the daemon's router already owns. The earlier guard listed
    // only `import`, and the acceptance run that "confirmed" it tested only
    // that one — `import-netcatty` is a separate POST route and a DELETE to it
    // answers 405, so it must be excluded too.
    for reserved in ["import", "import-netcatty", ".", ".."] {
        #expect(!Host(name: reserved, host: "test").canDeleteOverHTTP,
                "\(reserved) 与服务路径冲突，不得通过 HTTP 删除")
    }
    #expect(!Host(name: "..", host: "test").canUsePath)
    // Ordinary aliases, including the ones whose path encoding is interesting,
    // stay deletable.
    for ordinary in ["prod-db", "中文 主机", "a+b", "with space", "a.b"] {
        #expect(Host(name: ordinary, host: "test").canDeleteOverHTTP,
                "\(ordinary) 是普通别名，应可删除")
    }

    draft.passwordChange = .replace
    draft.password = " "
    draft.passphraseChange = .clear
    let credentials = try #require(JSONSerialization.jsonObject(with: encoder.encode(draft.write.host)) as? [String: Any])
    #expect(credentials["password"] as? String == " ")
    #expect(credentials["passphrase"] as? String == "")
}

@Test func hostTrustEncodesTheProbedKeyAndExplicitMissingSavedValue() throws {
    let payload = Data("""
      {"host":"test","address":"127.0.0.1:22","hostKeyAlgorithm":"ssh-ed25519",
       "fingerprintSha256":"SHA256:synthetic","trusted":false,"expectedFingerprintSha256":null}
      """.utf8)
    let probe = try Daemon.decode(HostFingerprint.self, from: payload)
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let request = try #require(JSONSerialization.jsonObject(with: encoder.encode(HostTrust(fingerprint: probe))) as? [String: Any])
    #expect(request["address"] as? String == "127.0.0.1:22")
    #expect(request["host_key_algorithm"] as? String == "ssh-ed25519")
    #expect(request["fingerprint_sha256"] as? String == "SHA256:synthetic")
    #expect(request["expected_fingerprint_sha256"] is NSNull)
}


@Test func managedKeyMetadataAndWriteBodiesUseDaemonWireFormat() throws {
    let inventory = """
        [{"name":"受管 密钥","private_path":"/tmp/受管 密钥","public_path":"/tmp/受管 密钥.pub",
          "key_type":"unknown","public_key":"","created_at":null}]
        """
    let key = try #require(Daemon.decode([ManagedKey].self, from: Data(inventory.utf8)).first)
    #expect(key.name == "受管 密钥" && key.publicKey.isEmpty)
    #expect(key.matches(path: "/tmp/受管 密钥"))
    #expect(!key.matches(path: "/tmp/other"))
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let generation = try encoder.encode(ManagedKey.Generate(name: key.name, comment: nil, algorithm: nil))
    let options = try #require(JSONSerialization.jsonObject(with: generation) as? [String: String])
    #expect(options == ["name": key.name])
    let imported = try encoder.encode(ManagedKey.Import(sourcePath: key.privatePath, name: key.name))
    let source = try #require(JSONSerialization.jsonObject(with: imported) as? [String: String])
    #expect(source["source_path"] == key.privatePath)
}

@Test func managedKeyReferencesResolveSymlinksOnlyForTheLocalService() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let privateKey = directory.appending(path: "fixture-key")
    let symlink = directory.appending(path: "alias")
    try Data("fixture".utf8).write(to: privateKey)
    try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: privateKey)

    let key = ManagedKey(name: privateKey.lastPathComponent, privatePath: privateKey.path,
                         publicPath: privateKey.path + ".pub", publicKey: "", keyType: "ed25519", createdAt: nil)
    #expect(HostReferenceSource.keyMatches(key, path: privateKey.path, remote: false))
    #expect(HostReferenceSource.keyMatches(key, path: symlink.path, remote: false))
    #expect(HostReferenceSource.keyMatches(key, path: privateKey.path, remote: true))
    #expect(!HostReferenceSource.keyMatches(key, path: symlink.path, remote: true))

    let differentKey = directory.appending(path: "other").appending(path: privateKey.lastPathComponent)
    for remote in [false, true] {
        #expect(!HostReferenceSource.keyMatches(key, path: differentKey.path, remote: remote))
        #expect(!HostReferenceSource.keyMatches(key, path: nil, remote: remote))
        #expect(!HostReferenceSource.keyMatches(key, path: "", remote: remote))
    }
}

@Test func managedKeyReferencesPreserveRemoteWindowsPaths() {
    let path = #"D:\service data\keys\fixture-key"#
    let key = ManagedKey(name: "fixture-key", privatePath: path, publicPath: path + ".pub",
                         publicKey: "", keyType: "ed25519", createdAt: nil)
    #expect(HostReferenceSource.keyMatches(key, path: path, remote: true))
    #expect(!HostReferenceSource.keyMatches(key, path: #"C:\service data\keys\fixture-key"#, remote: true))
}

@Test func macFix05FoldedGroupsExpandDuringSearchAndWelcomeHandlesAllStates() {
    let folded: Set<String> = ["prod"]
    #expect(!HostDirectory.isSectionExpanded(sectionId: "prod", query: "", foldedGroups: folded))
    #expect(HostDirectory.isSectionExpanded(sectionId: "prod", query: "web", foldedGroups: folded))
    #expect(HostDirectory.isSectionExpanded(sectionId: "dev", query: "", foldedGroups: folded))

    let waiting = WelcomeStatePresentation.resolve(
        state: .waitingService("offline"), discovering: false, selectedName: nil,
        canWriteHosts: true, canImportHosts: true)
    #expect(!waiting.showsCreate && !waiting.showsImport)

    let loading = WelcomeStatePresentation.resolve(
        state: .loading, discovering: false, selectedName: nil,
        canWriteHosts: true, canImportHosts: true)
    #expect(loading.title == L("正在读取主机列表…"))
    #expect(!loading.showsCreate && !loading.showsImport)

    let failed = WelcomeStatePresentation.resolve(
        state: .failed("HTTP 500"), discovering: false, selectedName: nil,
        canWriteHosts: true, canImportHosts: true)
    #expect(failed.title == L("读取主机列表失败"))
    #expect(!failed.showsCreate && !failed.showsImport)

    let empty = WelcomeStatePresentation.resolve(
        state: .empty, discovering: false, selectedName: nil,
        canWriteHosts: true, canImportHosts: true)
    #expect(empty.title == L("添加第一台主机"))
    #expect(empty.showsCreate && empty.showsImport)

    let hosts = WelcomeStatePresentation.resolve(
        state: .hosts, discovering: false, selectedName: "poc",
        canWriteHosts: true, canImportHosts: true)
    #expect(hosts.title == "poc")
    #expect(!hosts.showsCreate && !hosts.showsImport)
}
